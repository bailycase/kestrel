import AgentCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// How a host moves a running conversation between Kestrel and another harness: it holds the run at a boundary
// (`hold_at_boundary`), takes the conversation as it stands, gives it to the other harness, and that one continues
// it without a new message. Coming here, the conversation arrives as a seed (`--seed-history`) in the message shape the
// RPC wire speaks (`get_messages`), and the run continues through restart recovery (`get_restart_recovery`,
// `resume_session`), which also continues a run a restart cut off.

/// Holds a run before its next model request while a host asks for it, at a boundary any harness can continue from:
/// the conversation ends with the user's message or with tool results, none of them failed (a failure in the latest
/// batch reads like an interrupted call, so the run goes on to the next boundary).
/// A held run says so (`boundary_held`) only once its reader has passed the boundary (`passed`), so the host has every
/// message before it first.
final class BoundaryHold: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Boundaries the run reached and the reader passed, counted alike; a hold waiting to be said is at `announceAt`.
    private var reached = 0
    private var passed = 0
    private var announceAt: Int?
    private let announce: @Sendable () -> Void

    init(announce: @escaping @Sendable () -> Void) { self.announce = announce }

    /// Whether a run that reached this conversation may be held here.
    static func isClean(_ conversation: [Message]) -> Bool {
        guard let last = conversation.last else { return false }
        switch last {
        case .user, .userImages: return true
        case .assistant: return false
        case .tool: break
        }
        for message in conversation.reversed() {
            guard case .tool(let result) = message else { break }
            if result.isError { return false }
        }
        return true
    }

    /// Returns at once unless a host asked for a hold and this is a clean boundary; then when the host lets go
    /// (`set(false)`) or the run is stopped (`releaseAll`).
    func wait(_ conversation: [Message]) async {
        let (boundary, on) = lock.withLock { () -> (Int, Bool) in
            reached += 1
            return (reached, enabled)
        }
        guard on, Self.isClean(conversation) else { return }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool? in
                guard enabled else { return nil }
                waiters[id] = continuation
                if passed >= boundary { return true }
                announceAt = boundary
                return false
            }
            switch held {
            case nil: continuation.resume()
            case true?: announce()
            case false?: break
            }
        }
    }

    /// The reader passed the next boundary: a hold there is said now.
    func pass() {
        let say = lock.withLock { () -> Bool in
            passed += 1
            guard announceAt == passed else { return false }
            announceAt = nil
            return !waiters.isEmpty
        }
        if say { announce() }
    }

    var isHolding: Bool { lock.withLock { !waiters.isEmpty } }

    func set(_ on: Bool) {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            enabled = on
            guard !on else { return [] }
            announceAt = nil
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in released { waiter.resume() }
    }

    /// A stop lets a held run go, to end there; a host's request for holds stays.
    func releaseAll() {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            announceAt = nil
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in released { waiter.resume() }
    }
}

/// Continuing a run a restart or a hand-off left at a boundary, under the contract a host already uses for pi
/// (`get_restart_recovery`, `resume_session`, `get_recovery_operation`): the host reads a checkpoint, a token sealing
/// the conversation as it stands, and resumes with it under an operation id. Each accepted operation is written to
/// `<session-id>.harness-recovery` beside the session before the run starts, and again once it settles, so a host
/// asking after a crash learns that the outcome is unknown rather than continuing twice.
final class RecoveryLedger: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL?
    private var receipts: [[String: Any]] = []

    static let fileExtension = "harness-recovery"

    init(session: URL?) {
        url = session.map { $0.deletingPathExtension().appendingPathExtension(Self.fileExtension) }
        guard let url, let data = try? Data(contentsOf: url) else { return }
        for line in data.split(separator: 10) {
            if let receipt = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { receipts.append(receipt) }
        }
    }

    /// The latest receipt of `operationID` (lowercased), or nil when it was never accepted.
    func receipt(_ operationID: String) -> [String: Any]? {
        lock.withLock { receipts.last { $0["operationID"] as? String == operationID } }
    }

    /// A recovery accepted and never settled, after which the user said nothing: its outcome is unknown.
    func unsettled(after lastUser: Int) -> Bool {
        lock.withLock {
            var latest: [String: [String: Any]] = [:]
            for receipt in receipts { if let id = receipt["operationID"] as? String { latest[id] = receipt } }
            return latest.values.contains { $0["state"] as? String == "accepted" && ($0["transcriptCount"] as? Int ?? 0) > lastUser }
        }
    }

    func record(_ receipt: [String: Any]) {
        lock.withLock {
            receipts.append(receipt)
            guard let url, let data = try? JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) else { return }
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try? handle.write(contentsOf: data + Data([10]))
            try? handle.synchronize()
        }
    }

    /// What `get_restart_recovery` answers for this thread: a checkpoint to continue from, or why there is none, in the
    /// words pi's engine uses (`recovery_completed` when the last reply finished).
    static func state(thread: AgentThread, transcript: Transcript, ledger: RecoveryLedger, sessionID: String) -> [String: Any] {
        func refusal(_ reason: String) -> [String: Any] { ["version": 1, "refusal": reason] }
        let snapshot = thread.snapshot()
        guard !snapshot.isStreaming, !snapshot.isCompacting, snapshot.pendingMessageCount == 0 else { return refusal("recovery_busy") }
        let position = transcript.position
        if ledger.unsettled(after: position.lastUser) { return refusal("recovery_unknown") }
        let messages = snapshot.messages
        guard let last = messages.last else { return refusal("recovery_completed") }
        if case .assistant(let turn) = last {
            return refusal(turn.finishReason == .aborted || !turn.toolCalls.isEmpty ? "recovery_uncertain_tool" : "recovery_completed")
        }
        // Every call of the current turn has its result, and the latest batch failed nowhere.
        var pending = Set<String>()
        for message in messages.reversed() {
            if case .tool(let result) = message { pending.insert(result.callID); continue }
            if case .assistant(let turn) = message {
                if turn.toolCalls.contains(where: { !pending.contains($0.id) }) { return refusal("recovery_uncertain_tool") }
            }
            break
        }
        guard BoundaryHold.isClean(messages) else { return refusal("recovery_uncertain_tool") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lastJSON = (try? encoder.encode(last)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let fence = digest([sessionID, String(messages.count), String(position.count), lastJSON, snapshot.model,
                            snapshot.thinkingLevel ?? ""].joined(separator: "\u{0}"))
        let token = digest(fence + "\u{0}" + thread.currentTools().map(\.name).sorted().joined(separator: ","))
        return ["version": 1, "checkpoint": ["token": token, "fence": fence, "leafID": String(position.count)]]
    }

    static func digest(_ text: String) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        #else
        // Four FNV-1a lanes, each seeded differently: a stable 64-character seal where CryptoKit is missing.
        var out = ""
        for lane in 0..<4 {
            var hash: UInt64 = 0xcbf29ce484222325 &+ UInt64(lane)
            for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
            out += String(format: "%016llx", hash)
        }
        return out
        #endif
    }
}

/// Another harness's conversation given to a Kestrel session (`--seed-history <file>`): a JSON object with `messages`,
/// the conversation as a host shows it, in the RPC wire's message shape (`user`, `assistant`, `toolResult`, `custom`,
/// `branchSummary`, `compactionSummary`, `bashExecution`, each with its millisecond `timestamp`), and optionally
/// `context`, the messages the model was last given in the same shape (a compaction's summary first).
///
/// Only the messages newer than the session's newest are taken, so the same seed given twice changes nothing and a
/// conversation that comes back from the other harness adds only what was said there. Reasoning another provider
/// sealed for itself (signatures, encrypted or redacted reasoning) is left out: only its readable text stays, which no
/// provider is sent back. Tool call ids another provider can't take are renamed the same way in the call and its result,
/// and a call left without a result gets one that says so.
enum SeedHistory {
    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }

    /// The seed's messages newer than what `transcript` holds, added to it and to `session`. Returns how many.
    @discardableResult
    static func apply(_ file: URL, session: SessionStore, transcript: Transcript) throws -> Int {
        guard let data = try? Data(contentsOf: file),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let all = object["messages"] as? [[String: Any]] else {
            throw Failure(description: "cannot read the seed history at \(file.path)")
        }
        let newest = transcript.newestTime
        let wasEmpty = transcript.position.count == 0
        var fresh = wasEmpty ? all : all.filter { ($0["timestamp"] as? Double ?? 0) > newest }
        guard !fresh.isEmpty else { return 0 }
        fresh = answeringOrphans(fresh.map(sanitized))
        for message in fresh { transcript.append(message) }
        // What the model is given: the other harness's context when it says (rows only its own extensions show are not in
        // it), else the conversation itself.
        let context = (object["context"] as? [[String: Any]]).map { answeringOrphans($0.map(sanitized)) }
        let newer = context.map { wasEmpty ? $0 : $0.filter { ($0["timestamp"] as? Double ?? 0) > newest } } ?? fresh
        let compacted = newer.contains { $0["role"] as? String == "compactionSummary" }
        if wasEmpty || compacted {
            try session.append(fresh.flatMap(messages))
            if let context {
                try session.checkpoint(withoutStrayResults(context.flatMap(messages)))
            } else if compacted, let index = fresh.lastIndex(where: { $0["role"] as? String == "compactionSummary" }) {
                try session.checkpoint(withoutStrayResults(fresh[index...].flatMap(messages)))
            }
        } else {
            try session.append(newer.flatMap(messages))
        }
        return fresh.count
    }

    // MARK: - Messages

    /// A message as the transcript keeps it: what another provider sealed for itself left out, and tool call ids any
    /// provider takes.
    static func sanitized(_ message: [String: Any]) -> [String: Any] {
        var message = message
        if let id = message["toolCallId"] as? String { message["toolCallId"] = safeID(id) }
        guard var content = message["content"] as? [[String: Any]] else { return message }
        content = content.compactMap { block in
            var block = block
            switch block["type"] as? String {
            case "thinking":
                guard block["redacted"] as? Bool != true, let text = block["thinking"] as? String,
                      text.contains(where: { !$0.isWhitespace }) else { return nil }
                block = ["type": "thinking", "thinking": text]
            case "text":
                block.removeValue(forKey: "textSignature")
            case "toolCall":
                block.removeValue(forKey: "thoughtSignature")
                if let id = block["id"] as? String { block["id"] = safeID(id) }
            default:
                break
            }
            return block
        }
        message["content"] = content
        return message
    }

    /// Each call with no result gets one, right after its batch, saying the conversation moved on without it.
    static func answeringOrphans(_ messages: [[String: Any]]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var open: [(id: String, name: String, time: Double)] = []
        func close() {
            for call in open {
                out.append(["role": "toolResult", "toolCallId": call.id, "toolName": call.name, "isError": true,
                            "content": [["type": "text", "text": "No result: the conversation moved on before this call finished."]],
                            "timestamp": call.time])
            }
            open = []
        }
        for message in messages {
            let role = message["role"] as? String
            if role == "toolResult" {
                open.removeAll { $0.id == message["toolCallId"] as? String }
            } else {
                close()
            }
            out.append(message)
            if role == "assistant", let content = message["content"] as? [[String: Any]] {
                let time = message["timestamp"] as? Double ?? 0
                open = content.filter { $0["type"] as? String == "toolCall" }.compactMap { block in
                    (block["id"] as? String).map { ($0, block["name"] as? String ?? "", time) }
                }
            }
        }
        close()
        return out
    }

    /// A context a summary cut can start with a result whose call was summarized: no provider takes that.
    static func withoutStrayResults(_ context: [Message]) -> [Message] {
        var calls = Set<String>()
        return context.filter { message in
            switch message {
            case .assistant(let turn): calls.formUnion(turn.toolCalls.map(\.id)); return true
            case .tool(let result): return calls.contains(result.callID)
            default: return true
            }
        }
    }

    /// The model's messages for one in the wire's shape. A system message is Kestrel's own to write, and an assistant
    /// reply with nothing in it (an error's) is no turn to replay.
    static func messages(_ message: [String: Any]) -> [Message] {
        let blocks: [[String: Any]] = if let text = message["content"] as? String { [["type": "text", "text": text]] }
            else { message["content"] as? [[String: Any]] ?? [] }
        let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let images = blocks.filter { $0["type"] as? String == "image" }.compactMap { block -> ImageAttachment? in
            guard let data = block["data"] as? String, !data.isEmpty, let type = block["mimeType"] as? String else { return nil }
            return ImageAttachment(data: data, mimeType: type)
        }
        func user(_ text: String) -> [Message] {
            images.isEmpty ? (text.isEmpty ? [] : [.user(text)]) : [.userImages(text: text, images: images)]
        }
        switch message["role"] as? String {
        case "user":
            return user(text)
        case "custom":
            return user(text)
        case "assistant":
            let reasoning = blocks.filter { $0["type"] as? String == "thinking" }.compactMap { $0["thinking"] as? String }
                .filter { $0.contains { !$0.isWhitespace } }.joined(separator: "\n\n")
            let calls = blocks.filter { $0["type"] as? String == "toolCall" }.map { block in
                ToolCall(id: safeID(block["id"] as? String ?? ""), name: block["name"] as? String ?? "",
                         arguments: (block["arguments"]).flatMap { arguments -> String? in
                             guard JSONSerialization.isValidJSONObject(arguments),
                                   let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return nil }
                             return String(decoding: data, as: UTF8.self)
                         } ?? "{}")
            }
            guard !text.isEmpty || !calls.isEmpty else { return [] }
            let finish: FinishReason = switch message["stopReason"] as? String {
            case "toolUse": .toolCalls
            case "length": .length
            case "aborted": .aborted
            default: calls.isEmpty ? .stop : .toolCalls
            }
            return [.assistant(AssistantTurn(text: text, reasoning: reasoning.isEmpty ? nil : reasoning, toolCalls: calls, finishReason: finish))]
        case "toolResult":
            return [.tool(ToolMessage(callID: safeID(message["toolCallId"] as? String ?? ""), name: message["toolName"] as? String ?? "",
                                      content: text, isError: message["isError"] as? Bool ?? false, images: images))]
        case "compactionSummary":
            return [.user(Compactor.summaryPrefix + (message["summary"] as? String ?? ""))]
        case "branchSummary":
            guard let summary = message["summary"] as? String, !summary.isEmpty else { return [] }
            return [.user("The following is a summary of a branch that this conversation came back from:\n\n<summary>\n\(summary)\n</summary>")]
        case "bashExecution":
            guard message["excludeFromContext"] as? Bool != true, let command = message["command"] as? String else { return [] }
            let output = message["output"] as? String ?? ""
            return [.user("Ran `\(command)`\n```\n\(output)\n```")]
        default:
            return []
        }
    }

    /// A tool call id every provider takes (letters, digits, `_` and `-`, at most 64): another's is kept, a longer or
    /// stranger one becomes a stable name of its own.
    static func safeID(_ id: String) -> String {
        let allowed = id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 }
        if allowed, (1...64).contains(id.utf8.count) { return id }
        return "call_" + RecoveryLedger.digest(id).prefix(32)
    }
}
