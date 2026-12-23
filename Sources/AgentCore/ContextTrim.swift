import Foundation

/// Keeps the old, bulky parts of a long run out of what the model is sent, and leaves all of it in the thread
/// (`--trim-context`). A context fills with what the agent did, not what was said: tool output, the files it wrote,
/// screenshots. Before every model request:
///
/// 1. Any one tool result over a ceiling (about 6k tokens) is clipped to its head and tail around a line saying how
///    much was left out: a pure function of that result, so it never changes between requests.
/// 2. When the request has grown past a share of the window (55%), one batch clears the oldest clearable content until
///    the estimate is back under a lower share (33%), never anything in the last 8 model calls, at most one batch per 20
///    calls, and only when it frees something worth the cache it breaks. Cleared: tool result text and pictures, and
///    the long strings in old tool calls' arguments (a file a `write` or `edit` carried). Each becomes one line saying
///    what it was and about how big.
/// 3. The batch is remembered (its boundary, beside the session), so every later request clears exactly what it says:
///    the same bytes after a restart, and a provider's prompt cache is broken once per batch.
///
/// A call that carries one of those lines as an argument (the model copied it from its own old calls) is refused.
/// Never cleared: the person's messages, the model's own words and reasoning, a compaction's summary, the newest calls.
public final class ContextTrim: @unchecked Sendable {
    public struct Limits: Sendable, Equatable {
        public var clipTokens = 6000
        public var triggerPercent = 55
        public var targetPercent = 33
        public var keepCalls = 8
        public var gapCalls = 20

        public init() {}

        /// "clip,trigger,target,keep,gap"; a value out of range keeps its default, and a target not below the trigger
        /// keeps both defaults.
        public init(_ text: String) {
            let values = text.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            func value(_ index: Int, _ fallback: Int, _ range: ClosedRange<Int>) -> Int {
                guard index < values.count, let parsed = values[index], range.contains(parsed) else { return fallback }
                return parsed
            }
            clipTokens = value(0, clipTokens, 500...200_000)
            triggerPercent = value(1, triggerPercent, 10...95)
            targetPercent = value(2, targetPercent, 5...90)
            keepCalls = value(3, keepCalls, 1...1000)
            gapCalls = value(4, gapCalls, 1...10_000)
            if targetPercent >= triggerPercent { (triggerPercent, targetPercent) = (55, 33) }
        }
    }

    static let charsPerToken = 4
    static let imageTokens = 2100
    static let stubTokens = 40
    static let minItemTokens = 100
    static let argumentStringChars = 300
    static let clipMarkerRoom = 220

    public let limits: Limits
    private let file: URL?
    private let lock = NSLock()
    /// Messages before this index (of the conversation the thread keeps) are cleared.
    private var before = 0
    /// How many model calls the conversation held when the last batch was made.
    private var at = 0
    /// What the last request's prompt held, in tokens.
    private var used = 0
    private var batches = 0

    /// `file` remembers the boundary beside the session; nil keeps it in memory.
    public init(limits: Limits = Limits(), file: URL? = nil) {
        self.limits = limits
        self.file = file
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Int] {
            before = max(0, saved["before"] ?? 0)
            at = max(0, saved["at"] ?? 0)
        }
    }

    /// Where a session's boundary is kept: beside it, as `<session>.context-trim`.
    public static func file(beside session: URL?) -> URL? {
        session?.deletingPathExtension().appendingPathExtension("context-trim")
    }

    /// Changes each time a batch moves the boundary: what an earlier request sent is no longer a prefix of the next.
    public var generation: Int { lock.withLock { batches } }

    /// The prompt tokens of the last request.
    public func observe(promptTokens: Int) { lock.withLock { used = promptTokens } }

    /// A compaction rewrote the conversation: what it kept is all there is, and nothing of it is cleared.
    public func reset() {
        lock.withLock {
            before = 0
            at = 0
            batches += 1
        }
        save()
    }

    private func save() {
        guard let file else { return }
        let state = lock.withLock { ["before": before, "at": at] }
        if let data = try? JSONSerialization.data(withJSONObject: state) { try? data.write(to: file, options: .atomic) }
    }

    /// The conversation as the model is sent it, making a new batch first when it is due. `moved` is true when a batch
    /// moved the boundary just now.
    public func request(_ messages: [Message], window: Int) -> (messages: [Message], moved: Bool) {
        let (from, since, tokens) = lock.withLock { (before, at, used) }
        var moved = false
        if window > 0, tokens * 100 >= window * limits.triggerPercent {
            let count = messages.count { if case .assistant = $0 { true } else { false } }
            if count - since >= limits.gapCalls,
               let plan = Self.plan(messages, used: tokens, window: window, limits: limits, from: from), plan > from {
                lock.withLock {
                    before = plan
                    at = count
                    batches += 1
                }
                save()
                moved = true
            }
        }
        return (Self.trim(messages, before: lock.withLock { before }, limits: limits), moved)
    }

    // MARK: - Trimming

    static func tokens(_ characters: Int) -> Int { (characters + charsPerToken - 1) / charsPerToken }

    static func kilo(_ tokens: Int) -> String {
        guard tokens >= 1000 else { return String(tokens) }
        let text = String(format: "%.1f", Double(tokens) / 1000)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "k"
    }

    static func clipMarker(_ omitted: String) -> String {
        "[output trimmed in context: \(omitted). Re-run with a narrower command, or read the part you need.]"
    }

    static func resultStub(_ tool: String, about: String, tokens: Int) -> String {
        "[\(tool.isEmpty ? "tool" : tool)\(about.isEmpty ? "" : " \(about)") output removed from context: about \(kilo(tokens)) tokens. "
            + "It was shown earlier in this conversation; run it again if you need it.]"
    }

    static func imageStub(_ count: Int) -> String {
        "[\(count == 1 ? "image" : "\(count) images") removed from context. It was shown earlier in this conversation.]"
    }

    static func argumentStub(_ characters: Int) -> String {
        "[\(characters) characters removed from context. Not a value: never send it.]"
    }

    /// `text` as it is when it fits `limit` characters, else its head and tail around the marker.
    static func clip(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let budget = max(200, limit - clipMarkerRoom)
        let headBudget = Int((Double(budget) * 0.6).rounded(.up)), tailBudget = Int(Double(budget) * 0.4)
        var head = String(text.prefix(headBudget))
        if let cut = head.lastIndex(of: "\n"), head.distance(from: head.startIndex, to: cut) >= headBudget / 2 {
            head = String(head[...cut])
        }
        let rest = text.dropFirst(head.count)
        var tail = String(rest.suffix(tailBudget))
        if let cut = tail.firstIndex(of: "\n"), tail.distance(from: tail.startIndex, to: cut) <= tailBudget / 2 {
            tail = String(tail[tail.index(after: cut)...])
        }
        let hidden = rest.dropLast(tail.count)
        let lines = hidden.split(separator: "\n", omittingEmptySubsequences: false).count - (hidden.hasSuffix("\n") ? 1 : 0)
        let omitted = lines >= 2 ? "\(lines) lines" : "\(hidden.count) characters"
        return head + (head.hasSuffix("\n") ? "" : "\n") + clipMarker(omitted) + "\n" + tail
    }

    /// What a tool call was about, in a few words: the file it read or wrote, the command it ran.
    static func about(_ call: ToolCall?) -> String {
        guard let call, case .object(let fields)? = try? call.parsedArguments() else { return "" }
        for key in ["path", "file_path", "command", "pattern", "url", "query", "script"] {
            guard let value = fields[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            let line = (value.components(separatedBy: "\n").first ?? "").replacingOccurrences(of: "`", with: "'")
            return line.count > 70 ? String(line.prefix(67)) + "..." : line
        }
        return ""
    }

    /// A result cleared: its words and its pictures, each one line. Nil when there is nothing worth clearing.
    static func cleared(_ result: ToolMessage, call: ToolCall?, clipTokens: Int) -> (ToolMessage, saved: Int)? {
        let textTokens = tokens(result.content.count)
        let pictures = result.images?.count ?? 0
        let clearText = textTokens > minItemTokens
        guard clearText || pictures > 0 else { return nil }
        var next = result
        var saved = 0
        if clearText {
            next.content = resultStub(result.name, about: about(call), tokens: textTokens)
            saved += min(textTokens, clipTokens) - stubTokens
        }
        if pictures > 0 {
            next.images = nil
            next.content += "\n" + imageStub(pictures)
            saved += pictures * imageTokens - stubTokens
        }
        return (next, saved)
    }

    /// An assistant turn with the long strings of its tool calls' arguments cleared. A turn the provider replays from
    /// its own items (Responses, Anthropic) is kept as it is: what it sends back is those items.
    static func cleared(_ turn: AssistantTurn) -> (AssistantTurn, saved: Int)? {
        guard turn.responsesOutput == nil, turn.anthropicOutput == nil, !turn.toolCalls.isEmpty else { return nil }
        var next = turn
        var saved = 0
        for index in next.toolCalls.indices {
            guard let arguments = try? next.toolCalls[index].parsedArguments(),
                  let (value, freed) = clearStrings(arguments), freed > 0,
                  let data = try? JSONEncoder().encode(value) else { continue }
            next.toolCalls[index].arguments = String(decoding: data, as: UTF8.self)
            saved += freed
        }
        return saved > 0 ? (next, saved) : nil
    }

    static func clearStrings(_ value: JSONValue) -> (JSONValue, Int)? {
        switch value {
        case .string(let text) where text.count > argumentStringChars:
            let stub = argumentStub(text.count)
            return (.string(stub), tokens(text.count) - tokens(stub.count))
        case .array(let items):
            var saved = 0, changed = false
            let next = items.map { item -> JSONValue in
                guard let (value, freed) = clearStrings(item) else { return item }
                changed = true
                saved += freed
                return value
            }
            return changed ? (.array(next), saved) : nil
        case .object(let fields):
            var saved = 0, changed = false
            var next = fields
            for (key, item) in fields {
                guard let (value, freed) = clearStrings(item) else { continue }
                next[key] = value
                changed = true
                saved += freed
            }
            return changed ? (.object(next), saved) : nil
        default:
            return nil
        }
    }

    static func calls(_ messages: [Message]) -> [String: ToolCall] {
        var calls: [String: ToolCall] = [:]
        for case .assistant(let turn) in messages { for call in turn.toolCalls { calls[call.id] = call } }
        return calls
    }

    /// Every result clipped to the ceiling, and everything before `before` cleared.
    public static func trim(_ messages: [Message], before: Int, limits: Limits) -> [Message] {
        let clipChars = limits.clipTokens * charsPerToken
        let calls = before > 0 ? calls(messages) : [:]
        // Keep the original array storage until a message actually changes.
        var result = messages
        for index in messages.indices {
            switch messages[index] {
            case .assistant(let turn) where index < before:
                if let (next, _) = cleared(turn) { result[index] = .assistant(next) }
            case .tool(let tool):
                if index < before, let (next, _) = cleared(tool, call: calls[tool.callID], clipTokens: limits.clipTokens) {
                    result[index] = .tool(next)
                } else if tool.content.utf8.count > clipChars, tool.content.count > clipChars {
                    var next = tool
                    next.content = clip(tool.content, limit: clipChars)
                    result[index] = .tool(next)
                }
            default: break
            }
        }
        return result
    }

    /// The boundary of the next batch: the oldest messages whose clearing brings `used` down to the target share of
    /// `window`, never reaching into the last `keepCalls` calls. Nil when nothing is clearable, or too little to be
    /// worth the provider's cache.
    static func plan(_ messages: [Message], used: Int, window: Int, limits: Limits, from: Int) -> Int? {
        let need = Double(used) - Double(window * limits.targetPercent) / 100
        let assistants = messages.indices.filter { if case .assistant = messages[$0] { true } else { false } }
        guard need > 0, assistants.count > limits.keepCalls else { return nil }
        let reach = assistants[assistants.count - limits.keepCalls]
        let calls = calls(messages)
        var saved = 0
        var before = reach
        for index in max(0, from)..<reach {
            let freed: Int
            switch messages[index] {
            case .tool(let result): freed = cleared(result, call: calls[result.callID], clipTokens: limits.clipTokens)?.saved ?? 0
            case .assistant(let turn): freed = cleared(turn)?.saved ?? 0
            default: freed = 0
            }
            guard freed > 0 else { continue }
            saved += freed
            if Double(saved) >= need {
                before = min(index + 1, reach)
                break
            }
        }
        return saved >= max(2000, window / 100) ? before : nil
    }

    // MARK: - Placeholders

    /// The path of the first string in `value` that is exactly one of the lines left where something was cleared.
    public static func placeholder(in value: JSONValue, path: String = "arguments") -> String? {
        switch value {
        case .string(let text): return isStub(text) ? path : nil
        case .array(let items):
            for (index, item) in items.enumerated() { if let found = placeholder(in: item, path: "\(path)[\(index)]") { return found } }
            return nil
        case .object(let fields):
            for key in fields.keys.sorted() { if let found = placeholder(in: fields[key]!, path: "\(path).\(key)") { return found } }
            return nil
        default:
            return nil
        }
    }

    static func isStub(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("["), text.hasSuffix("]") else { return false }
        if text == imageStub(1) { return true }
        if let match = text.firstMatch(of: #/^\[(\d{1,15}) /#), let count = Int(match.1) {
            if text == argumentStub(count) || text == "[\(count) characters removed from context]" || text == imageStub(count) { return true }
        }
        return text.hasSuffix(" tokens. It was shown earlier in this conversation; run it again if you need it.]")
            && text.contains(" output removed from context: about ")
    }

    /// Why a call that carries a placeholder was not run.
    public static func refusal(tool: String, path: String) -> String {
        "The \"\(tool)\" call was not run: \(path) is a placeholder Kestrel leaves where it removed old text from your context, "
            + "not a value. Read the source file or reconstruct the argument from available context. If you can't recover it, "
            + "ask for the missing text rather than retrying the placeholder."
    }
}
