import AgentCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Message-free recovery, under the contract a host already uses for pi: going on with a turn that failed or was stopped
/// (`recover_checkpoint`, a person's Continue, offered in `get_state`'s `checkpointRecovery`), or that the process ending
/// cut short or another harness held at a boundary and handed over (`get_restart_recovery`, then `resume_session`), with no
/// message invented (`AgentThread.resume`). A host reads a checkpoint, a token sealing the conversation as it stands, and
/// continues it under an operation id. Each accepted operation's receipt is written, and synced, to
/// `<session-id>.harness-recovery` beside the session before any model call, and again once the run settles, so a repeated
/// or lost request never runs a continuation twice and a host that restarts can read what became of it
/// (`get_recovery_operation`), or learn that its outcome is unknown.
final class Recovery: @unchecked Sendable {
    static let fileExtension = "harness-recovery"

    private let lock = NSLock()
    /// The latest receipt of each operation, by its lowercased id.
    private var receipts: [String: [String: Any]] = [:]
    private let file: FileHandle?

    /// The receipts beside `session`, or kept in memory without one.
    init(session: URL?) {
        guard let session else { file = nil; return }
        let url = session.deletingPathExtension().appendingPathExtension(Self.fileExtension)
        let fd = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        file = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        // One receipt a line; a later line for the same operation is its newer state. A partial last line is skipped.
        for line in ((try? file?.readToEnd()) ?? Data()).split(separator: 10) {
            guard let receipt = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let id = receipt["operationID"] as? String else { continue }
            receipts[id.lowercased()] = receipt
        }
    }

    /// The latest receipt of `operationID`, or nil when it was never accepted or refused.
    func receipt(_ operationID: String) -> [String: Any]? { lock.withLock { receipts[operationID.lowercased()] } }

    /// Whether a continuation of the failure `failedEntryID` was taken, or may have been.
    func consumed(_ failedEntryID: String) -> Bool {
        lock.withLock { receipts.values.contains { $0["failedEntryID"] as? String == failedEntryID && $0["state"] as? String != "refused" } }
    }

    /// A continuation accepted and never settled, after which the user said nothing (the transcript's latest user message is
    /// at `lastUser`): its outcome is unknown.
    func unsettled(after lastUser: Int) -> Bool {
        lock.withLock {
            receipts.values.contains { $0["state"] as? String == "accepted" && ($0["transcriptCount"] as? Int ?? 0) > lastUser }
        }
    }

    /// Saves `receipt` (synced) as its operation's state.
    func record(_ receipt: [String: Any]) throws {
        guard let id = receipt["operationID"] as? String else { return }
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) + Data([10])
        try lock.withLock {
            if let file {
                try file.write(contentsOf: data)
                try file.synchronize()
            }
            receipts[id.lowercased()] = receipt
        }
    }

    /// The continuation `operationID` ran to its end, stopped or not: its outcome is in the conversation.
    func settle(_ operationID: String) {
        guard var receipt = receipt(operationID) else { return }
        receipt["state"] = "settled"
        try? record(receipt)
    }

    // MARK: - Checkpoints

    /// What `get_restart_recovery` answers: a checkpoint to continue from, or why there is none, in the words pi's engine
    /// uses (`recovery_completed` when the last reply finished). A checkpoint needs a still thread whose conversation ends
    /// with input the model hasn't answered: a message, or the results of every call of the model's last turn. Its fence
    /// names the conversation as it stands; its token also names the tools, so a host continues only what it saw.
    static func restartState(thread: AgentThread, transcript: Transcript, recovery: Recovery, sessionID: String) -> [String: Any] {
        func refusal(_ reason: String) -> [String: Any] { ["version": 1, "refusal": reason] }
        let snapshot = thread.snapshot()
        guard !snapshot.isStreaming, !snapshot.isCompacting, snapshot.pendingMessageCount == 0 else { return refusal("recovery_busy") }
        let position = transcript.position
        if recovery.unsettled(after: position.lastUser) { return refusal("recovery_unknown") }
        let messages = snapshot.messages
        guard let last = messages.last else { return refusal("recovery_completed") }
        if case .assistant(let turn) = last {
            return refusal(turn.finishReason == .aborted || !turn.toolCalls.isEmpty ? "recovery_uncertain_tool" : "recovery_completed")
        }
        // Every call of the current turn has its result.
        var answered = Set<String>()
        for message in messages.reversed() {
            if case .tool(let result) = message { answered.insert(result.callID); continue }
            if case .assistant(let turn) = message, turn.toolCalls.contains(where: { !answered.contains($0.id) }) {
                return refusal("recovery_uncertain_tool")
            }
            break
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lastJSON = (try? encoder.encode(last)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let fence = digest(sessionID, String(messages.count), String(position.count), lastJSON, snapshot.model, snapshot.thinkingLevel ?? "")
        let token = digest(fence, thread.currentTools().map(\.name).sorted().joined(separator: ","))
        return ["version": 1, "checkpoint": ["token": token, "fence": fence, "leafID": String(position.count)]]
    }

    /// What a person's Continue goes on with (`get_state`'s `checkpointRecovery`): the transcript's newest message is the
    /// assistant's error or stop, and the conversation ends with input the model hasn't answered.
    static func failureState(thread: AgentThread, transcript: Transcript, recovery: Recovery, sessionID: String) -> [String: Any] {
        func refusal(_ reason: String) -> [String: Any] { ["version": 1, "refusal": reason] }
        switch thread.continuation() {
        case .busy: return refusal("recovery_busy")
        case .uncertainTool: return refusal("recovery_uncertain_tool")
        case .complete: return refusal("recovery_not_failed")
        case .ready(let records):
            guard let last = transcript.lastMessage(), last["role"] as? String == "assistant",
                  ["error", "aborted"].contains(last["stopReason"] as? String ?? ""),
                  let time = (last["timestamp"] as? NSNumber)?.int64Value else { return refusal("recovery_not_failed") }
            let failed = "failure:\(time)"
            if recovery.consumed(failed) { return refusal("recovery_consumed") }
            return ["version": 1, "checkpoint": ["token": digest(sessionID, "failure", failed, String(records)), "failedEntryID": failed]]
        }
    }

    /// A stable 64-character digest of `parts`, for a checkpoint's token and fence: the same conversation at the same point
    /// gives the same one, and parts never run together.
    static func digest(_ parts: String...) -> String {
        let text = parts.joined(separator: "\u{0}")
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        #else
        // Four FNV-1a lanes, each seeded differently, where CryptoKit is missing.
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
