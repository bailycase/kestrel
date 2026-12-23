import AgentCore
import Foundation

/// The thread as a host shows it: every message exactly as its `message_end` carried it, in order,
/// with the time it was made. It is kept apart from the model's context (`SessionStore`), which a
/// compaction rewrites and which has no times, in `<session-id>.harness-transcript` beside the
/// session: one JSON message per line, appended as each message ends.
final class Transcript: @unchecked Sendable {
    struct Counts {
        var user = 0, assistant = 0, toolResults = 0
        var total: Int { user + assistant + toolResults }
    }

    static let fileExtension = "harness-transcript"

    private let lock = NSLock()
    /// Each message's JSON, so `get_messages` never encodes the history again.
    private var lines: [Data] = []
    private var tally = Counts()
    private var lastStamp = 0.0
    /// The newest message's own time (ms), 0 for none: what a seed is newer than.
    private var newest = 0.0
    /// How many messages there are, and where the latest user message is among them (-1 for none).
    private var lastUser = -1
    private var promised = 0
    private let file: FileHandle?

    /// Opens the transcript beside `session`, or keeps it in memory without one. A session saved before
    /// transcripts existed gets one made from its messages, timed from the session's creation.
    init(session: SessionStore?, provider: String, model: String) {
        guard let session else { file = nil; return }
        let url = session.url.deletingPathExtension().appendingPathExtension(Self.fileExtension)
        let existed = FileManager.default.fileExists(atPath: url.path)
        let fd = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        file = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        if existed, let data = try? file?.readToEnd() {
            // A killed writer can leave a partial last line: it is dropped, and the file cut back to the last whole one.
            var end = 0
            for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { break }
                note(object, Data(line))
                end += line.count + 1
            }
            if end < data.count { try? file?.truncate(atOffset: UInt64(end)) }
        } else {
            let start = (session.initial.header.createdAt.timeIntervalSince1970 * 1000).rounded(.down)
            for (index, message) in session.initial.transcript.enumerated() {
                append(Self.message(message, at: start + Double(index), provider: provider, model: model))
            }
        }
    }

    /// The next message's time in milliseconds: now, and always later than the one before it, so a time names one message.
    func stamp() -> Double {
        lock.withLock {
            lastStamp = max(lastStamp + 1, (Date().timeIntervalSince1970 * 1000).rounded(.down))
            return lastStamp
        }
    }

    func append(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        lock.withLock {
            note(message, data)
            try? file?.write(contentsOf: data + Data([10]))
        }
    }

    private func note(_ message: [String: Any], _ data: Data) {
        lines.append(data)
        switch message["role"] as? String {
        case "user":
            lastUser = lines.count - 1
            tally.user += 1
            if promised > 0 { promised -= 1 }
        case "assistant": tally.assistant += 1
        case "toolResult": tally.toolResults += 1
        default: break
        }
        if let time = message["timestamp"] as? Double {
            lastStamp = max(lastStamp, time)
            newest = max(newest, time)
        }
    }

    /// The newest message's time in milliseconds, 0 when there are none.
    var newestTime: Double { lock.withLock { newest } }

    /// How many messages the transcript holds, and the index of its latest user message (-1 for none).
    var position: (count: Int, lastUser: Int) { lock.withLock { (lines.count, lastUser) } }

    /// What the transcript holds, counting a prompt that was accepted and is about to be written: a host that asks
    /// right after its prompt is taken reads it as part of the thread.
    var counts: Counts {
        lock.withLock {
            var counts = tally
            counts.user += promised
            return counts
        }
    }

    /// The newest message, as the transcript holds it.
    func lastMessage() -> [String: Any]? {
        guard let line = lock.withLock({ lines.last }) else { return nil }
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    /// A prompt was accepted; its message follows.
    func promiseUser() { lock.withLock { promised += 1 } }

    /// The run ended: whatever was promised and never written is not coming.
    func settlePromises() { lock.withLock { promised = 0 } }

    /// Writes the whole transcript to `url`, for a fork of the whole session. Never over a file that is there.
    func copy(to url: URL) {
        let messages = lock.withLock { lines }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        for line in messages { try? handle.write(contentsOf: line + Data([10])) }
        try? handle.close()
    }

    /// A `get_messages` response holding the whole transcript.
    func response(id: String?) -> Data {
        let messages = lock.withLock { lines }
        var data = Data(#"{"command":"get_messages","data":{"messages":["#.utf8)
        for (index, line) in messages.enumerated() {
            if index > 0 { data.append(44) }
            data.append(line)
        }
        data.append(Data(#"]},"success":true,"type":"response""#.utf8))
        if let id, let encoded = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed) {
            data.append(Data(#","id":"#.utf8))
            data.append(encoded)
        }
        data.append(125)
        return data
    }

    // MARK: - Messages

    static func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }

    static func user(_ text: String, images: [ImageAttachment] = [], at time: Double) -> [String: Any] {
        var content: [[String: Any]] = text.isEmpty && !images.isEmpty ? [] : [Self.text(text)]
        for image in images { content.append(["type": "image", "data": image.data, "mimeType": image.mimeType]) }
        return ["role": "user", "content": content, "timestamp": time]
    }

    static func toolResult(_ result: ToolMessage, at time: Double) -> [String: Any] {
        ["role": "toolResult", "toolCallId": result.callID, "toolName": result.name,
         "content": [text(result.content)] + (result.images ?? []).map { ["type": "image", "data": $0.data, "mimeType": $0.mimeType] },
         "isError": result.isError, "timestamp": time]
    }

    /// An assistant message. `arguments` are a call's decoded arguments.
    static func assistant(
        thinking: String?, text: String, calls: [ToolCall], stopReason: String, errorMessage: String? = nil,
        usage: Usage? = nil, cost: Double? = nil, api: String, provider: String, model: String, at time: Double,
        arguments: (ToolCall) -> JSONValue? = { try? $0.parsedArguments() }
    ) -> [String: Any] {
        var content: [[String: Any]] = []
        if let thinking, !thinking.isEmpty { content.append(["type": "thinking", "thinking": thinking]) }
        if !text.isEmpty { content.append(Self.text(text)) }
        for call in calls {
            content.append(["type": "toolCall", "id": call.id, "name": call.name,
                            "arguments": arguments(call).map(jsonObject) ?? [String: Any]()])
        }
        var message: [String: Any] = [
            "role": "assistant", "content": content, "api": api, "provider": provider, "model": model,
            "stopReason": stopReason, "timestamp": time, "usage": Self.usage(usage ?? Usage(), cost: cost),
        ]
        if let errorMessage { message["errorMessage"] = errorMessage }
        return message
    }

    /// A host message (`HostMessage`), in the shape of pi's custom message.
    static func custom(_ message: HostMessage, at time: Double) -> [String: Any] {
        var record: [String: Any] = ["role": "custom", "customType": message.customType, "content": message.content,
                                     "display": message.display, "timestamp": time]
        if let details = message.details { record["details"] = jsonObject(details) }
        return record
    }

    /// Where a compaction replaced the model's older context with `summary`. The messages before it stay in the transcript.
    /// `keptMessages`: how many of the messages before it the model's context still holds after the summary.
    static func compactionSummary(_ summary: String, tokensBefore: Int, keptMessages: Int? = nil, at time: Double) -> [String: Any] {
        var message: [String: Any] = ["role": "compactionSummary", "summary": summary, "tokensBefore": tokensBefore, "timestamp": time]
        if let keptMessages { message["keptMessages"] = keptMessages }
        return message
    }

    static func usage(_ usage: Usage, cost: Double?) -> [String: Any] {
        ["input": max(usage.cacheMissTokens - usage.cacheWriteTokens, 0), "output": usage.outputTokens, "cacheRead": usage.cacheHitTokens,
         "cacheWrite": usage.cacheWriteTokens, "cacheWrite1h": usage.longCacheWriteTokens,
         "totalTokens": usage.totalTokens,
         "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": cost ?? 0]]
    }

    /// A saved message, for a session that has no transcript of its own yet.
    static func message(_ message: Message, at time: Double, provider: String, model: String) -> [String: Any] {
        switch message {
        case .user(let text): user(text, at: time)
        case .userImages(let text, let images): user(text, images: images, at: time)
        case .tool(let result): toolResult(result, at: time)
        case .assistant(let turn):
            assistant(thinking: turn.reasoning, text: turn.text, calls: turn.toolCalls, stopReason: turn.finishReason.rpcStopReason,
                      api: "openai-completions", provider: provider, model: model, at: time)
        }
    }
}
