import Foundation
import Testing
@testable import AgentCore

/// `AgentThread.resume`: a turn a failure cut short goes on from the conversation as it stands, with no message invented.
@Suite("Resuming a turn")
struct ResumeTests {

    @Test func aFailedTurnGoesOnWithNoNewMessage() async throws {
        let provider = ScriptedProvider([.failure(ProviderError.unauthorized(status: 401, body: "expired")), .turn(AssistantTurn(text: "done"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        #expect(thread.continuation() == .complete, "nothing said yet")
        for await _ in thread.send("hello") {}
        #expect(thread.continuation() == .ready(records: 1), "the failure left the message unanswered")

        var users = 0
        var settled = false
        for await event in thread.resume() {
            if case .userMessage = event { users += 1 }
            if case .settled = event { settled = true }
        }
        #expect(settled && users == 0, "a continuation adds no message")
        #expect(thread.messages().count == 2)
        #expect(provider.requests.count == 2)
        #expect(provider.requests[1].messages.filter { if case .user = $0 { true } else { false } }.count == 1)
        #expect(thread.continuation() == .complete)
    }

    @Test func aCompletedTurnHasNothingToContinue() async throws {
        let thread = AgentThread(sessionID: "s", model: "m", provider: ScriptedProvider([.turn(AssistantTurn(text: "hi"))]), tools: [])
        for await _ in thread.send("hello") {}
        var failed = false
        for await event in thread.resume() { if case .failed = event { failed = true } }
        #expect(failed && thread.messages().count == 2)
    }
}
