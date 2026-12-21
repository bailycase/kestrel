import AgentCore
import Dispatch
import Foundation

/// The host's say at points of a run other than whether a call may run (`HostGate`): what the model reads of a call's
/// result (`tool_result_request`), whether a run settles or carries on (`settle_gate_request`), and what becomes of a
/// prompt before Kestrel takes it (`input_gate_request`). Each is written as `{"type":"<kind>_request","id",…}` and waits
/// for `{"type":"<kind>_response","id",…}`. An answer that never comes, or the run stopping, leaves Kestrel doing what it
/// would have done alone: the result as it was, the run settling, the prompt taken.
final class HostHooks: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<Answer?, Never>] = [:]
    /// An answer's fields, handed from the reading thread to the call that waits.
    private struct Answer: @unchecked Sendable { let fields: [String: Any] }
    private var counter = 0
    private var inputGate = false
    private let send: @Sendable ([String: Any]) -> Void
    private let timeout: Double

    init(timeout: Double, send: @escaping @Sendable ([String: Any]) -> Void) {
        self.timeout = timeout.isFinite && timeout > 0 ? min(timeout, 9_000_000_000) : 120
        self.send = send
    }

    /// Whether prompts wait for the host's `input_gate_response` (`set_input_gate`).
    var asksAboutInput: Bool {
        get { lock.withLock { inputGate } }
        set { lock.withLock { inputGate = newValue } }
    }

    /// Writes one request and waits for its answer; nil when none came.
    func ask(_ kind: String, _ fields: [String: Any]) async -> [String: Any]? {
        let id: String = lock.withLock {
            counter += 1
            return "\(kind)_\(counter)"
        }
        let answer: Answer? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { pending[id] = continuation }
                if Task.isCancelled { resolve(id, nil); return }
                var record = fields
                record["type"] = kind + "_request"
                record["id"] = id
                send(record)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.resolve(id, nil) }
            }
        } onCancel: { self.resolve(id, nil) }
        return answer?.fields
    }

    func respond(id: String, _ raw: [String: Any]) { resolve(id, Answer(fields: raw)) }

    func failAll() {
        let waiting = lock.withLock { let all = pending; pending.removeAll(); return all }
        for continuation in waiting.values { continuation.resume(returning: nil) }
    }

    private func resolve(_ id: String, _ answer: Answer?) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(returning: answer)
    }

    // MARK: - Reading answers

    /// `messages` of an answer: `{customType, content, display?, details?, context?}` each; one without a type or
    /// content is left out.
    static func messages(_ value: Any?) -> [HostMessage] {
        (value as? [[String: Any]] ?? []).compactMap(message)
    }

    static func message(_ raw: [String: Any]) -> HostMessage? {
        guard let type = raw["customType"] as? String, !type.isEmpty, let content = raw["content"] as? String else { return nil }
        return HostMessage(customType: type, content: content, display: flag(raw["display"]) ?? true,
                           details: raw["details"].flatMap(jsonValue), context: flag(raw["context"]) ?? true)
    }

    /// A JSON Boolean only: a number is not a flag.
    static func flag(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func jsonValue(_ value: Any) -> JSONValue? {
        guard JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: [value]),
              case .array(let items)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return items.first
    }

    /// The host's say after a call: `{content?, isError?}` replaces what the model reads; an empty answer keeps it.
    func review(names: Set<String>?) -> @Sendable (ToolCall, JSONValue, ToolOutput) async -> ToolOutput? {
        { [self] call, arguments, output in
            guard names?.contains(call.name) ?? true else { return nil }
            let answer = await ask("tool_result", ["toolCallId": call.id, "toolName": call.name, "arguments": jsonObject(arguments),
                                                   "content": output.content, "isError": output.isError])
            guard let answer, answer["content"] is String || Self.flag(answer["isError"]) != nil else { return nil }
            return ToolOutput(content: answer["content"] as? String ?? output.content,
                              isError: Self.flag(answer["isError"]) ?? output.isError, images: output.images)
        }
    }

    /// Before a run settles: `{messages?, continue?}`.
    func settleGate() -> SettleGate {
        SettleGate { [self] outcome in
            let answer = await ask("settle_gate", ["outcome": outcome.rawValue])
            return SettleGate.Decision(messages: Self.messages(answer?["messages"]), continues: Self.flag(answer?["continue"]) ?? false)
        }
    }
}

/// Work that runs one piece at a time, in the order it was handed over.
final class SerialLane: @unchecked Sendable {
    private let continuation: AsyncStream<@Sendable () async -> Void>.Continuation

    init() {
        let (stream, continuation) = AsyncStream<@Sendable () async -> Void>.makeStream()
        self.continuation = continuation
        Task { for await work in stream { await work() } }
    }

    func run(_ work: @escaping @Sendable () async -> Void) { continuation.yield(work) }
}

/// Slash commands the host runs itself (`register_commands`), listed by `get_commands` after Kestrel's own: the host
/// takes a prompt that names one before it reaches Kestrel.
final class HostCommands: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String: Any]] = []

    var listing: [[String: Any]] { lock.withLock { items } }

    /// Replaces the list: `{name, description?, argumentHint?}` each.
    func set(_ raw: [[String: Any]]) {
        let named = raw.compactMap { item -> [String: Any]? in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            var entry: [String: Any] = ["name": name, "description": item["description"] as? String ?? "", "source": "extension",
                                        "sourceInfo": ["path": "host:\(name)"]]
            if let hint = item["argumentHint"] as? String { entry["argumentHint"] = hint }
            return entry
        }
        lock.withLock { items = named }
    }
}
