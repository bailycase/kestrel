import Dispatch
import Foundation
import AgentCore

/// The host's answer path for tools it registered over the wire. Each call
/// parks a continuation under an id and the host resumes it with `tool_response`.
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
        onOutput: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> ToolOutput {
        let id = nextID()
        let event: [String: Any] = ["type": "tool_request", "id": id, "toolName": tool, "arguments": jsonObject(arguments)]
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { pending[id] = Pending(continuation: continuation, output: onOutput) }
                if Task.isCancelled { cancel(id); return }
                send(event)
                lock.withLock {
                    // A fast host may reply while the request is being written.
                    guard pending[id] != nil else { return }
                    let deadline = DispatchTime.now() + timeout
                    pending[id]?.deadline = deadline
                    if deadline < nextDeadline { schedule(deadline) }
                }
            }
        } onCancel: { self.cancel(id) }
    }

    private func cancel(_ id: String) {
        let request = lock.withLock { pending.removeValue(forKey: id) }
        request?.continuation.resume(returning: .error("cancelled"))
    }

    /// A host can publish output while its tool runs; it reaches the wire as
    /// `tool_execution_update` through the normal tool output path.
    func chunk(id: String, text: String) {
        let output = lock.withLock { pending[id]?.output }
        output?(text)
    }

    func resume(id: String, content: String, isError: Bool) {
        // Leave the shared wake armed. It holds no reference to this reply.
        let request = lock.withLock { pending.removeValue(forKey: id) }
        request?.continuation.resume(returning: isError ? .error(content) : .text(content))
    }

    func failAll(_ message: String) {
        let waiting = lock.withLock {
            let waiting = pending
            pending.removeAll()
            schedule(.distantFuture)
            return waiting
        }
        for request in waiting.values { request.continuation.resume(returning: .error(message)) }
    }

    // Timer state and pending requests are updated together. A timer event
    // already queued when a reply arrives can only finish still-expired calls.
    private func expire() {
        let expired = lock.withLock {
            guard nextDeadline != .distantFuture else { return [Pending]() }
            // A timer event may arrive early or already be queued. Re-arm
            // even if the earliest pending deadline hasn't changed.
            nextDeadline = .distantFuture
            let now = DispatchTime.now()
            let ids = pending.compactMap { id, request in
                request.deadline.map { $0 <= now } == true ? id : nil
            }
            let completed = ids.compactMap { pending.removeValue(forKey: $0) }
            reschedule()
            return completed
        }
        for request in expired {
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

struct HostTool: Tool {
    let name: String
    let description: String
    let parameters: JSONValue
    let bridge: HostToolBridge
    let isMutating = true

    func call(arguments: JSONValue) async throws -> ToolOutput {
        await bridge.request(tool: name, arguments: arguments)
    }

    func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        await bridge.request(tool: name, arguments: arguments, onOutput: context.emitOutput)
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
