import AgentCore
import AgentTools
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A helper another agent runs (`--child`): it never reaches a person, only the agent that started it. It reports to
/// that parent with `shepherd_parent_message`, waits on background jobs with `wait` without going deaf to the parent's
/// messages, pauses before its next model request when the parent says so, and runs only the tools it was given
/// (`--tools`). The parent reads all of it from the RPC wire, the same way it reads any helper.
enum ChildMode {
    static let parentMessage = "shepherd_parent_message"
    static let waitTool = "wait"
    static let pauseCommand = "/shepherd-child-pause"
    static let continueCommand = "/shepherd-child-continue"

    /// The built-in tools a `--tools` list names, by the names a host uses for any harness's helpers (`read`, `bash`,
    /// `edit`, `write`, `grep`, `find`, `ls`) or Kestrel's own (`shell`, `search`, `codemode`). Several names can mean
    /// one tool (`grep`, `find` and `ls` are all `search`); each tool comes once, in a fixed order.
    static func tools(named names: [String], workspace: Workspace, outputStore: ToolOutputStore,
                      shouldStop: @escaping @Sendable () -> Bool) -> [any Tool] {
        let wanted = Set(names)
        let read = wanted.contains("read")
        let search = !wanted.isDisjoint(with: ["grep", "find", "ls", "search"])
        let edit = wanted.contains("edit"), write = wanted.contains("write")
        let shell = !wanted.isDisjoint(with: ["bash", "shell"])
        var tools: [any Tool] = []
        if read { tools.append(ReadTool(workspace: workspace)) }
        #if os(macOS) || os(Linux)
        if search { tools.append(SearchTool(workspace: workspace, shouldStop: shouldStop)) }
        #endif
        if edit { tools.append(EditTool(workspace: workspace)) }
        if write { tools.append(WriteTool(workspace: workspace)) }
        #if os(macOS) || os(Linux)
        if shell { tools.append(ShellTool(workspace: workspace, shouldStop: shouldStop)) }
        #endif
        #if os(macOS)
        if wanted.contains("codemode") {
            var inner: [any Tool] = tools.filter { !($0 is ShellTool) }
            inner.append(ReadOutputTool(store: outputStore))
            tools.append(CodemodeTool(workspaceTools: inner, shouldStop: shouldStop))
        }
        #endif
        // A shell's long output is paged with read_output.
        if shell { tools.append(ReadOutputTool(store: outputStore)) }
        return tools
    }

    /// The names of `requested` this launch provides, as they were asked for: what the parent checks a helper has.
    static func available(_ requested: [String], tools: [any Tool]) -> [String] {
        let present = Set(tools.map(\.name))
        return requested.filter { name in
            switch name {
            case "bash", "shell": present.contains("shell")
            case "grep", "find", "ls", "search": present.contains("search")
            default: present.contains(name)
            }
        }
    }

    // MARK: - Pause

    /// Holds a helper's run before its next model request while paused. Tools in flight finish; an abort releases it.
    final class Pause: @unchecked Sendable {
        private let lock = NSLock()
        private var paused = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        var isPaused: Bool { lock.withLock { paused } }

        func pause() { lock.withLock { paused = true } }

        /// Continues a paused helper, and releases a run that waits.
        func resume() {
            let released: [CheckedContinuation<Void, Never>] = lock.withLock {
                paused = false
                defer { waiters.removeAll() }
                return waiters
            }
            for waiter in released { waiter.resume() }
        }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    guard paused else { return true }
                    waiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }

    // MARK: - Sleep

    static let longSleepSeconds = 60.0
    static let sleepRefusal = "This command sleeps for a minute or more. While a command runs, your parent's messages can't reach you. "
        + "Start the long job in the background with its output in a file (cmd > /tmp/job.log 2>&1 &), then call \(waitTool) with "
        + "that file and a pattern, or its pid; \(waitTool) also takes plain seconds. It returns as soon as the condition holds or your parent writes."

    /// The seconds a shell command spends in `sleep` before it returns, or 0. `sleep 2m`, `sleep 1e2`, `sleep infinity`
    /// and chains like `sleep 30; sleep 40` count. Quoted text doesn't, nor a sleep in a job put in the background
    /// (`sleep 90 &`, `(sleep 90; kill $pid) &`), which returns at once. `sleep $N` can't be read, so it passes.
    static func sleepSeconds(_ command: String) -> Double {
        var text = command.replacing(/'[^']*'|"(?:[^"\\]|\\.)*"/, with: "''")
        text = text.replacing(/\d*[<>]&\d*|&[<>]/, with: " ")
        text = text.replacing(/\([^()]*\)[^;&|()\n]*&(?!&)/, with: " ")
        // Split on the separators, keeping each to know what follows a part.
        var parts: [(String, String?)] = []
        var rest = Substring(text)
        while let match = rest.firstMatch(of: /&&|\|\||;|\||&|\n/) {
            parts.append((String(rest[..<match.range.lowerBound]), String(match.output)))
            rest = rest[match.range.upperBound...]
        }
        parts.append((String(rest), nil))
        var total = 0.0
        for (part, separator) in parts where separator != "&" {
            for match in part.matches(of: /(?:^|[\s(])sleep\s+(infinity|\d+(?:\.\d+)?(?:e\d+)?)([smhd]?)(?=$|[\s)])/) {
                if match.output.1 == "infinity" { return .infinity }
                let unit: Double = ["": 1, "s": 1, "m": 60, "h": 3600, "d": 86400][String(match.output.2)] ?? 1
                total += (Double(match.output.1) ?? 0) * unit
            }
        }
        return total
    }

    /// Refuses a shell command that sleeps a minute or more, when the helper has `wait` instead.
    static let sleepGate = ToolGate { call, arguments in
        guard call.name == "shell", let command = arguments["command"]?.stringValue,
              sleepSeconds(command) >= longSleepSeconds else { return .allow() }
        return .deny(sleepRefusal)
    }
}

/// How a helper reports to its parent. The result is the record itself, as JSON, which the parent reads from
/// `tool_execution_end`; a question (`needsReply`) is the helper's last act of its turn.
struct ParentMessageTool: Tool {
    let name = ChildMode.parentMessage
    let description = "Ask your parent, or update your child record with progress. You never reach the user: when you are blocked on a question or a decision that is not yours to make, ask your parent, never the user. Set needsReply: true with your question (options: when it has a few possible answers) and finish this turn; the parent is notified, then answers it or asks the user and passes the answer down, and you continue with it. Without needsReply this only updates your child record, without interrupting the parent. Your final answer is delivered automatically; do not also send it here."
    var isMutating: Bool { false }
    let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "message": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(16384)]),
            "needsReply": .object(["type": .string("boolean")]),
            "options": .object(["type": .string("array"), "maxItems": .number(6),
                                "items": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(200)])]),
            "short": .object(["type": .string("string"),
                              "description": .string("For a question: what you need in 1-3 words, shown beside your parent's thread in Shepherd's sidebar while you wait (e.g. \"retention?\", \"approve plan\").")]),
        ]),
        "required": .array([.string("message")]),
    ])

    func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let message = arguments["message"]?.stringValue, !message.isEmpty, message.utf8.count <= 16384 else {
            throw ToolError.invalidArguments("message is required (at most 16 KiB)")
        }
        let needsReply = arguments["needsReply"]?.boolValue == true
        var record: [String: Any] = ["shepherdParentMessage": message, "needsReply": needsReply]
        if needsReply {
            if case .array(let options)? = arguments["options"] {
                let texts = options.compactMap(\.stringValue).filter { !$0.isEmpty }.prefix(6).map { String($0.prefix(200)) }
                if !texts.isEmpty { record["options"] = Array(texts) }
            }
            if let short = arguments["short"]?.stringValue?.split(whereSeparator: \.isWhitespace).joined(separator: " "), !short.isEmpty {
                record["short"] = String(short.prefix(120))
            }
        }
        let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        return .text(String(decoding: data, as: UTF8.self))
    }
}

/// Waits for a background job without going deaf to the parent: a file appearing or holding a pattern, a process
/// exiting, or the seconds passing. It returns within a second of a parent's message arriving.
struct WaitTool: Tool {
    static let maxSeconds = 3600.0
    let name = ChildMode.waitTool
    let description = "Wait for a background job without going deaf to your parent: until a file exists, a file contains a pattern (a regular expression, e.g. \"Test run with|error:\"), a process exits, or the seconds pass, at most 3600. Returns within a second when your parent sends you a message, so you can read it and decide whether to keep waiting. With a file it ends with the file's last lines. Use it instead of sleep in bash."
    var isMutating: Bool { false }
    let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "seconds": .object(["type": .string("number"), "minimum": .number(1), "maximum": .number(3600), "description": .string("The most to wait, in seconds.")]),
            "file": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(4096), "description": .string("Wait until this file exists, or contains pattern.")]),
            "pattern": .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(500), "description": .string("A regular expression to wait for in file.")]),
            "pid": .object(["type": .string("integer"), "minimum": .number(2), "description": .string("Wait until this process exits.")]),
        ]),
        "required": .array([.string("seconds")]),
    ])

    let cwd: URL
    /// Whether a message from the parent waits for this helper.
    let pending: @Sendable () -> Bool
    var tick: Duration = .seconds(1)

    func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let seconds = arguments["seconds"]?.doubleValue, seconds >= 1, seconds <= Self.maxSeconds else {
            throw ToolError.invalidArguments("seconds must be between 1 and 3600")
        }
        let pattern = arguments["pattern"]?.stringValue
        let fileArgument = arguments["file"]?.stringValue
        if pattern != nil && fileArgument == nil { throw ToolError.invalidArguments("pattern needs file: the file to look for it in.") }
        var regex: NSRegularExpression?
        if let pattern {
            do { regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) }
            catch { throw ToolError.invalidArguments("pattern isn't a regular expression: \(error.localizedDescription)") }
        }
        let file = fileArgument.map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : cwd.appendingPathComponent($0) }
        let pid = arguments["pid"]?.intValue
        let watching = file != nil || pid != nil
        let clock = ContinuousClock(), started = clock.now, deadline = started + .seconds(seconds)
        var offset = 0
        func met() -> Bool {
            if let pid { return kill(pid_t(pid), 0) != 0 && errno == ESRCH }
            guard let file, let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return false }
            guard let regex else { return true }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            if size < offset { offset = 0 }
            let from = max(0, offset - 4096, size - 4 * 1024 * 1024)
            guard size > from, let handle = try? FileHandle(forReadingFrom: file) else { return false }
            defer { try? handle.close() }
            try? handle.seek(toOffset: UInt64(from))
            let data = (try? handle.read(upToCount: size - from)) ?? Data()
            offset = size
            let text = String(decoding: data, as: UTF8.self)
            return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        var outcome = "timeout"
        while true {
            try Task.checkCancellation()
            if watching && met() { outcome = "met"; break }
            if pending() { outcome = "message"; break }
            let now = clock.now
            if now >= deadline { break }
            try await Task.sleep(for: min(tick, deadline - now))
        }
        let waited = Int(((clock.now - started) / .seconds(1)).rounded())
        let what: String? = pid.map { "process \($0) exited" }
            ?? (pattern.map { "\(fileArgument!) has /\($0)/" } ?? fileArgument.map { "\($0) exists" })
        var text: String
        switch outcome {
        case "met": text = "Done after \(waited)s: \(what ?? "")."
        case "message": text = "Stopped after \(waited)s: your parent sent you a message, which you'll read next. Decide from it whether to wait again."
        default: text = what.map { "Timed out after \(waited)s; not yet: \($0)." } ?? "Waited \(waited)s."
        }
        if let file, let fileArgument, let tail = Self.tail(of: file) { text += "\nLast lines of \(fileArgument):\n\(tail)" }
        return .text(text)
    }

    static func tail(of file: URL, lines: Int = 15) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let length = min(size, 16 * 1024)
        try? handle.seek(toOffset: size - length)
        let text = String(decoding: (try? handle.read(upToCount: Int(length))) ?? Data(), as: UTF8.self)
        return text.components(separatedBy: "\n").suffix(lines + 1).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Messages in the shape the RPC wire carries them (`get_messages`, `message_end`), read back into a conversation: how a
/// helper starts from a copy of its parent's (`--seed-messages`), whatever harness the parent runs on.
enum WireMessages {
    /// One JSON message per line. A line that is no message is skipped; a parent's own notes (`custom` messages) read as
    /// what the user said, as the parent's model read them.
    static func read(_ data: Data) -> [Message] {
        var messages: [Message] = []
        for line in data.split(separator: 10) {
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            if let message = message(object) { messages.append(message) }
        }
        return Self.answered(messages)
    }

    static func message(_ object: [String: Any]) -> Message? {
        let blocks: [[String: Any]]
        if let text = object["content"] as? String { blocks = [["type": "text", "text": text]] }
        else { blocks = object["content"] as? [[String: Any]] ?? [] }
        func text() -> String {
            blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        }
        func images() -> [ImageAttachment] {
            blocks.compactMap { block in
                guard block["type"] as? String == "image", let data = block["data"] as? String,
                      let mime = block["mimeType"] as? String else { return nil }
                return ImageAttachment(data: data, mimeType: mime)
            }
        }
        switch object["role"] as? String {
        case "user", "custom":
            let pictures = images()
            let words = text()
            if !pictures.isEmpty { return .userImages(text: words, images: pictures) }
            return words.isEmpty ? nil : .user(words)
        case "assistant":
            var calls: [ToolCall] = []
            var thinking: [String] = []
            for block in blocks {
                switch block["type"] as? String {
                case "toolCall":
                    guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                    let arguments = block["arguments"].flatMap { value -> String? in
                        guard JSONSerialization.isValidJSONObject(value) else { return nil }
                        return (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) }
                    } ?? "{}"
                    calls.append(ToolCall(id: id, name: name, arguments: arguments))
                case "thinking":
                    if let text = block["thinking"] as? String, !text.isEmpty { thinking.append(text) }
                default: break
                }
            }
            let stop = object["stopReason"] as? String
            let reason: FinishReason = switch stop {
            case "toolUse": .toolCalls
            case "length": .length
            case "aborted": .aborted
            default: calls.isEmpty ? .stop : .toolCalls
            }
            let words = text()
            guard !words.isEmpty || !calls.isEmpty else { return nil }
            return .assistant(AssistantTurn(text: words, reasoning: thinking.isEmpty ? nil : thinking.joined(separator: "\n"),
                                            toolCalls: calls, finishReason: reason))
        case "toolResult":
            guard let id = object["toolCallId"] as? String else { return nil }
            let pictures = images()
            return .tool(ToolMessage(callID: id, name: object["toolName"] as? String ?? "", content: text(),
                                     isError: object["isError"] as? Bool ?? false, images: pictures.isEmpty ? nil : pictures))
        case "compactionSummary":
            guard let summary = object["summary"] as? String, !summary.isEmpty else { return nil }
            return .user("The conversation so far, summarized:\n\n" + summary)
        default:
            return nil
        }
    }

    /// Cuts the conversation before the first tool call that has no result (the call that started this helper, among
    /// others), so a provider is never handed a call without its answer.
    static func answered(_ messages: [Message]) -> [Message] {
        var open: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            switch message {
            case .assistant(let turn): for call in turn.toolCalls { open[call.id] = index }
            case .tool(let result): open[result.callID] = nil
            default: break
            }
        }
        guard let cut = open.values.min() else { return messages }
        return Array(messages[..<cut])
    }
}
