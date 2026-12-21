import Foundation
import Testing
@testable import AgentCore

/// A conversation another process left at a boundary continues without a new message, and a host can hold a run before
/// its next model request.
@Suite("Resume and boundary holds")
struct ResumeAndBoundaryTests {
    private func drain(_ stream: AsyncStream<ThreadEvent>) async -> [ThreadEvent] {
        var events: [ThreadEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    @Test func resumeContinuesFromAToolResultWithoutAddingAUserMessage() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "done after the tool"))])
        let history: [Message] = [
            .user("list the files"),
            .assistant(AssistantTurn(text: "", toolCalls: [ToolCall(id: "c1", name: "shell", arguments: "{}")], finishReason: .toolCalls)),
            .tool(ToolMessage(callID: "c1", name: "shell", content: "a.txt", isError: false)),
        ]
        let thread = AgentThread(sessionID: "s", messages: history, model: "m", provider: provider, tools: [])
        #expect(thread.canResume)
        let events = await drain(thread.resume())
        #expect(!events.contains { if case .userMessage = $0 { true } else { false } }, "nothing is said in the user's name")
        #expect(events.contains { if case .settled(aborted: false) = $0 { true } else { false } })
        #expect(provider.requests.first?.messages == history, "the model is asked with the conversation as it stood")
        #expect(thread.messages().count == 4)
        if case .assistant(let turn)? = thread.messages().last { #expect(turn.text == "done after the tool") }
        else { Issue.record("the run's reply is the last message") }
    }

    @Test func resumeRefusesAConversationThatEndedWithAReply() async {
        let thread = AgentThread(sessionID: "s", messages: [.user("hi"), .assistant(AssistantTurn(text: "hello"))], model: "m",
                                 provider: ScriptedProvider([]), tools: [])
        #expect(!thread.canResume)
        let events = await drain(thread.resume())
        #expect(events.contains { if case .failed(.invalidInput) = $0 { true } else { false } })
        #expect(!thread.isRunning, "a refused resume leaves the thread idle")
    }

    @Test func aHookBeforeEachRequestSeesTheBoundaryAndCanHoldTheRun() async {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "", toolCalls: [ToolCall(id: "c1", name: "missing", arguments: "{}")], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "finished")),
        ])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        let seen = Seen()
        thread.setBeforeRequest { conversation in
            seen.add(conversation.last)
            try? await Task.sleep(for: .milliseconds(20))
        }
        _ = await drain(thread.send("go"))
        let boundaries = seen.all
        #expect(boundaries.count == 2, "one before each request")
        if case .user("go")? = boundaries.first {} else { Issue.record("the first boundary follows the prompt") }
        if case .tool(let result)? = boundaries.last { #expect(result.callID == "c1") } else { Issue.record("the second follows the tool's result") }
    }

    @Test func aStopWhileHeldEndsTheRunThere() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "never"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        let gate = Gate()
        thread.setBeforeRequest { _ in await gate.wait() }
        let run = Task { await drain(thread.send("go")) }
        try await Task.sleep(for: .milliseconds(50))
        thread.abort()
        gate.open()
        let events = await run.value
        #expect(events.contains { if case .settled(aborted: true) = $0 { true } else { false } })
        #expect(provider.requests.isEmpty, "no model request after the hold")
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Message?] = []
    var all: [Message?] { lock.withLock { values } }
    func add(_ value: Message?) { lock.withLock { values.append(value) } }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock { () -> Bool in
                if opened { return true }
                waiter = continuation
                return false
            }
            if resume { continuation.resume() }
        }
    }
    func open() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            opened = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}
