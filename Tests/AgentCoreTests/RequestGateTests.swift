import Foundation
import Testing
@testable import AgentCore

/// A host holds a run before its next model request (a helper's pause), and adds context that starts no run.
@Suite("Request gate and context")
struct RequestGateTests {
    final class Gate: @unchecked Sendable {
        let lock = NSLock()
        var held = 0
        var waiter: CheckedContinuation<Void, Never>?
        func wait() async {
            await withCheckedContinuation { continuation in lock.withLock { held += 1; waiter = continuation } }
        }
        func release() { lock.withLock { let w = waiter; waiter = nil; return w }?.resume() }
        var waiting: Bool { lock.withLock { waiter != nil } }
    }

    @Test func aRunWaitsAtTheGateBeforeItsModelRequest() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "done"))])
        let thread = AgentThread(sessionID: "gate", model: "m", provider: provider, tools: [])
        let gate = Gate()
        thread.setRequestGate { await gate.wait() }
        let stream = thread.send("go")
        let consumer = Task { for await _ in stream {} }
        for _ in 0..<200 where !gate.waiting { try await Task.sleep(for: .milliseconds(5)) }
        #expect(gate.waiting)
        #expect(provider.requests.isEmpty)
        gate.release()
        await consumer.value
        #expect(provider.requests.count == 1)
        #expect(thread.messages().last == .assistant(AssistantTurn(text: "done")))
    }

    @Test func contextJoinsAtOnceWhenIdleAndAfterTheRunOtherwise() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "first"))])
        let thread = AgentThread(sessionID: "context", model: "m", provider: provider, tools: [])
        thread.addContext("idle note")
        #expect(thread.messages() == [.user("idle note")])
        #expect(!thread.isRunning)
        let gate = Gate()
        thread.setRequestGate { await gate.wait() }
        let stream = thread.send("go")
        let consumer = Task { for await _ in stream {} }
        for _ in 0..<200 where !gate.waiting { try await Task.sleep(for: .milliseconds(5)) }
        thread.addContext("late note")
        gate.release()
        await consumer.value
        // The note never makes the run take another turn: one request, and the note after its answer.
        #expect(provider.requests.count == 1)
        #expect(thread.messages().suffix(2) == [.assistant(AssistantTurn(text: "first")), .user("late note")])
    }
}
