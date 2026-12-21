import AgentCore
import Dispatch
import Foundation

/// The host's say over tool calls (`set_tool_gate`). While it is on, each call the host asked about is written as
/// `{"type":"tool_gate_request","id","toolCallId","toolName","arguments"}` and waits for
/// `{"type":"tool_gate_response","id","action":"allow"|"deny","reason","arguments"}`. An answer that never comes
/// denies the call: a permission rule that cannot be asked must not read as permission.
final class HostGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<ToolGate.Decision, Never>] = [:]
    private var counter = 0
    private let send: @Sendable ([String: Any]) -> Void
    private let timeout: Double

    init(timeout: Double, send: @escaping @Sendable ([String: Any]) -> Void) {
        self.timeout = timeout.isFinite && timeout > 0 ? min(timeout, 9_000_000_000) : 120
        self.send = send
    }

    /// `review`: what the host says after each call it asks about (`HostHooks.review`), when it asked for results too.
    func gate(tools: [String]?, review: (@Sendable (ToolCall, JSONValue, ToolOutput) async -> ToolOutput?)? = nil) -> ToolGate {
        // A later registration must not narrow the gate protecting a script already running.
        let names = tools.map(Set.init)
        var gate = ToolGate(decide: { [self] call, arguments in
            guard names?.contains(call.name) ?? true else { return .allow() }
            return await decide(call, arguments)
        }, review: review)
        // Requests and reviews are already correlated by id for concurrent all-read batches.
        gate.supportsReadPhases = true
        return gate
    }

    private func decide(_ call: ToolCall, _ arguments: JSONValue) async -> ToolGate.Decision {
        let id = lock.withLock {
            counter += 1
            return "gate_\(counter)"
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { pending[id] = continuation }
                if Task.isCancelled { resolve(id, .deny("cancelled")); return }
                send(["type": "tool_gate_request", "id": id, "toolCallId": call.id, "toolName": call.name, "arguments": jsonObject(arguments)])
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.resolve(id, .deny("Blocked: the host did not answer whether \(call.name) may run."))
                }
            }
        } onCancel: { self.resolve(id, .deny("cancelled")) }
    }

    func respond(id: String, action: String, reason: String?, arguments: JSONValue?) {
        switch action {
        case "allow": resolve(id, .allow(replacing: arguments))
        default: resolve(id, .deny(reason?.isEmpty == false ? reason! : "Blocked by the host."))
        }
    }

    func failAll(_ message: String) {
        let waiting = lock.withLock { let all = pending; pending.removeAll(); return all }
        for continuation in waiting.values { continuation.resume(returning: .deny(message)) }
    }

    private func resolve(_ id: String, _ decision: ToolGate.Decision) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(returning: decision)
    }
}
