import Foundation
import Testing
@testable import AgentCore

/// The host's say over a run: messages it adds, whether a run settles, and what the model reads of a call's result.
struct HostHookTests {
    private func events(_ stream: AsyncStream<ThreadEvent>) async -> [ThreadEvent] {
        var all: [ThreadEvent] = []
        for await event in stream { all.append(event) }
        return all
    }

    private func hosts(_ events: [ThreadEvent]) -> [HostMessage] {
        events.compactMap { if case .hostMessage(let message) = $0 { message } else { nil } }
    }

    @Test func aSettleGateCarriesTheRunOnWithItsMessage() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "first")), .turn(AssistantTurn(text: "second"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        let asked = Counter()
        thread.setSettleGate(SettleGate { outcome in
            #expect(outcome == .completed)
            guard asked.bump() == 1 else { return .init() }
            return .init(messages: [HostMessage(customType: "goal.continue", content: "keep going", display: false)], continues: true)
        })
        let all = await events(thread.send("start"))
        #expect(asked.value == 2)
        #expect(all.filter { if case .settled = $0 { true } else { false } }.count == 1)
        #expect(hosts(all).map(\.customType) == ["goal.continue"])
        #expect(thread.messages() == [.user("start"), .assistant(AssistantTurn(text: "first")), .user("keep going"),
                                      .assistant(AssistantTurn(text: "second"))])
        #expect(provider.requests.count == 2)
    }

    @Test func aStoppedRunNeverCarriesOn() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "first"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        thread.setSettleGate(SettleGate { _ in
            thread.abort()
            return .init(messages: [HostMessage(customType: "x", content: "more")], continues: true)
        })
        let all = await events(thread.send("start"))
        #expect(provider.requests.count == 1)
        // What it said stays for the next run, which the model reads.
        #expect(thread.messages().last == .user("more"))
        #expect(hosts(all).count == 1)
    }

    @Test func aMessageTheModelDoesNotReadIsOnlyShown() {
        let thread = AgentThread(sessionID: "s", model: "m", provider: ScriptedProvider([]), tools: [])
        guard case .shown = thread.post(HostMessage(customType: "hook", content: "ran", context: false)) else {
            Issue.record("expected shown"); return
        }
        guard case .appended = thread.post(HostMessage(customType: "hook", content: "context")) else {
            Issue.record("expected appended"); return
        }
        #expect(thread.messages() == [.user("context")])
    }

    @Test func aTriggeringMessageStartsARun() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "on it"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        guard case .started(let stream) = thread.post(HostMessage(customType: "goal.start", content: "work", display: false), triggerTurn: true) else {
            Issue.record("expected a run"); return
        }
        let all = await events(stream)
        #expect(hosts(all).map(\.content) == ["work"])
        #expect(!all.contains { if case .userMessage = $0 { true } else { false } })
        #expect(thread.messages() == [.user("work"), .assistant(AssistantTurn(text: "on it"))])
    }

    @Test func aReviewChangesWhatTheModelReadsOfAResult() async {
        let call = ToolCall(id: "c1", name: "echo", arguments: "{}")
        let provider = ScriptedProvider([.turn(AssistantTurn(toolCalls: [call], finishReason: .toolCalls)), .turn(AssistantTurn(text: "done"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider,
                                 tools: [EchoTool(name: "echo", counter: EchoTool.Counter())])
        thread.setToolGate(ToolGate(decide: { _, _ in .allow() }, review: { call, _, output in
            ToolOutput(content: output.content + "\nfeedback on \(call.name)", isError: output.isError)
        }))
        _ = await events(thread.send("go"))
        guard case .tool(let result) = thread.messages()[2] else { Issue.record("no result"); return }
        #expect(result.content.hasSuffix("feedback on echo"))
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() -> Int { lock.withLock { count += 1; return count } }
        var value: Int { lock.withLock { count } }
    }
}
