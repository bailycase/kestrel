import Dispatch
import Foundation
import AgentCore

/// The host's answer path for tools it registered over the wire. Each call
/// parks a continuation under an id and the host resumes it with `tool_response`.
/// A call that ends without the host's answer (the run was aborted, the call's
/// task was cancelled, or it timed out) tells the host with
/// `{"type":"tool_cancel","id","reason"}`, so it can stop the work; a late
/// answer to it is acknowledged and dropped.
final class HostToolBridge: @unchecked Sendable {
    private struct Pending {
        let continuation: CheckedContinuation<ToolOutput, Never>
        let output: @Sendable (String) -> Void
        var deadline: DispatchTime?
    }

    private let lock = NSLock()
    private var pending: [String: Pending] = [:]
    private var timer: (any DispatchSourceTimer)?
    private var nextDeadline = DispatchTime.distantFuture
    private var counter = 0
    private let send: @Sendable ([String: Any]) -> Void
    /// How long a call waits for the host before it comes back as an error.
    private let timeout: Double

    init(timeout: Double = 120, send: @escaping @Sendable ([String: Any]) -> Void) {
        // Keep DispatchTime's nanosecond conversion in range.
        self.timeout = timeout.isFinite && timeout >= 0 ? min(timeout, 9_000_000_000) : 120
        self.send = send
    }

    deinit { timer?.cancel() }

    func request(
        tool: String,
        arguments: JSONValue,
        callID: String? = nil,
        onOutput: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> ToolOutput {
        let id = nextID()
        var event: [String: Any] = ["type": "tool_request", "id": id, "toolName": tool, "arguments": jsonObject(arguments)]
        // The model's call this answers, so the host can tie what it starts to that call's row.
        if let callID { event["toolCallId"] = callID }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { pending[id] = Pending(continuation: continuation, output: onOutput) }
                // Never sent: the host has nothing to stop.
                if Task.isCancelled { cancel(id, notify: false); return }
                send(event)
                lock.withLock {
                    // A fast host may reply while the request is being written.
                    guard pending[id] != nil else { return }
                    let deadline = DispatchTime.now() + timeout
                    pending[id]?.deadline = deadline
                    if deadline < nextDeadline { schedule(deadline) }
                }
            }
        } onCancel: { self.cancel(id, notify: true) }
    }

    private func cancel(_ id: String, notify: Bool) {
        guard let request = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
        if notify { send(Self.cancelNotice(id, reason: "cancelled")) }
        request.continuation.resume(returning: .error("cancelled"))
    }

    /// What tells the host a call it was asked for no longer waits for its answer.
    static func cancelNotice(_ id: String, reason: String) -> [String: Any] {
        ["type": "tool_cancel", "id": id, "reason": reason]
    }

    /// A host can publish output while its tool runs; it reaches the wire as
    /// `tool_execution_update` through the normal tool output path.
    func chunk(id: String, text: String) {
        let output = lock.withLock { pending[id]?.output }
        output?(text)
    }

    func resume(id: String, content: String, isError: Bool, images: [ImageAttachment] = []) {
        // Leave the shared wake armed. It holds no reference to this reply.
        let request = lock.withLock { pending.removeValue(forKey: id) }
        request?.continuation.resume(returning: ToolOutput(content: content, isError: isError, images: images))
    }

    /// Ends every waiting call with `message`. `notify` is the reason the host is told for each (`tool_cancel`); nil
    /// tells it nothing, as when it has gone.
    func failAll(_ message: String, notify reason: String? = nil) {
        let waiting = lock.withLock {
            let waiting = pending
            pending.removeAll()
            schedule(.distantFuture)
            return waiting
        }
        if let reason {
            for id in waiting.keys.sorted() { send(Self.cancelNotice(id, reason: reason)) }
        }
        for request in waiting.values { request.continuation.resume(returning: .error(message)) }
    }

    // Timer state and pending requests are updated together. A timer event
    // already queued when a reply arrives can only finish still-expired calls.
    private func expire() {
        let expired = lock.withLock {
            guard nextDeadline != .distantFuture else { return [(String, Pending)]() }
            // A timer event may arrive early or already be queued. Re-arm
            // even if the earliest pending deadline hasn't changed.
            nextDeadline = .distantFuture
            let now = DispatchTime.now()
            let ids = pending.compactMap { id, request in
                request.deadline.map { $0 <= now } == true ? id : nil
            }
            let completed = ids.compactMap { id in pending.removeValue(forKey: id).map { (id, $0) } }
            reschedule()
            return completed
        }
        for (id, _) in expired { send(Self.cancelNotice(id, reason: "timeout")) }
        for (_, request) in expired {
            request.continuation.resume(returning: .error("the host did not answer the tool call"))
        }
    }

    private func reschedule() {
        schedule(pending.values.lazy.compactMap(\.deadline).min() ?? .distantFuture)
    }

    private func schedule(_ deadline: DispatchTime) {
        guard deadline != nextDeadline else { return }
        nextDeadline = deadline
        if timer == nil {
            let source = DispatchSource.makeTimerSource()
            source.setEventHandler { [weak self] in self?.expire() }
            source.activate()
            timer = source
        }
        timer?.schedule(deadline: deadline)
    }

    private func nextID() -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return "hosttool_\(counter)"
    }
}

struct HostTool: ToolBatchBarrier {
    var needsBarrier: Bool { isMutating }
    let name: String
    let description: String
    let parameters: JSONValue
    let bridge: HostToolBridge
    let isMutating: Bool

    init(_ definition: RPCHostTool, bridge: HostToolBridge) {
        name = definition.name
        description = definition.description
        parameters = definition.parameters
        self.bridge = bridge
        isMutating = definition.parallelRead != true
    }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        await bridge.request(tool: name, arguments: arguments)
    }

    func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        await bridge.request(tool: name, arguments: arguments, callID: context.callID, onOutput: context.emitOutput)
    }
}

func jsonObject(_ value: JSONValue) -> Any {
    switch value {
    case .null: return NSNull()
    case .bool(let flag): return flag
    case .number(let number): return number
    case .string(let text): return text
    case .array(let items): return items.map(jsonObject)
    case .object(let fields): return fields.mapValues(jsonObject)
    }
}

/// A `tool_response`'s `content` as JSONSerialization read it: a string, or MCP-style blocks
/// (`RPCToolResponseContent`). Anything else is empty text.
func toolResponseContent(_ content: Any?) -> RPCToolResponseContent {
    if let text = content as? String { return RPCToolResponseContent(text: text) }
    guard let blocks = content as? [Any] else { return RPCToolResponseContent(text: "") }
    var texts: [String] = []
    var images: [RPCImagePayload] = []
    for case let block as [String: Any] in blocks {
        switch block["type"] as? String {
        case "text":
            if let text = block["text"] as? String { texts.append(text) }
        case "image":
            if let data = block["data"] as? String, let mimeType = block["mimeType"] as? String, !data.isEmpty, !mimeType.isEmpty {
                images.append(RPCImagePayload(data: data, mimeType: mimeType))
            }
        default:
            continue
        }
    }
    return RPCToolResponseContent(text: texts.joined(separator: "\n"), images: images)
}
