import Foundation
import Testing
@testable import AgentCore

/// The thinking level has to reach the provider request, and only levels the
/// model publishes become a `reasoning_effort`.
struct ThinkingLevelTests {
    private func body(model: String = "deepseek-flash", level: String?) throws -> [String: Any] {
        let provider = OpenAIProvider(baseURL: URL(string: "https://example.com")!, apiKey: "k")
        let request = ChatRequest(
            model: model,
            messages: [.user("hi")],
            thinkingLevel: level
        )
        let urlRequest = try provider.makeURLRequest(request)
        return try JSONSerialization.jsonObject(with: urlRequest.httpBody!) as! [String: Any]
    }

    @Test func aLevelEnablesThinkingAndItsEffort() throws {
        let fields = try body(level: "high")
        let thinking = fields["thinking"] as? [String: String]
        #expect(thinking?["type"] == "enabled")
        #expect(fields["reasoning_effort"] as? String == "high")
    }

    @Test func offDisablesThinking() throws {
        let fields = try body(level: "off")
        let thinking = fields["thinking"] as? [String: String]
        #expect(thinking?["type"] == "disabled")
        #expect(fields["reasoning_effort"] == nil)
    }

    @Test func noLevelSendsNothing() throws {
        let fields = try body(level: nil)
        #expect(fields["thinking"] == nil)
        #expect(fields["reasoning_effort"] == nil)
    }

    @Test func anUnpublishedEffortIsNotSent() throws {
        // deepseek-flash publishes low, high and max, not medium.
        let fields = try body(level: "medium")
        let thinking = fields["thinking"] as? [String: String]
        #expect(thinking?["type"] == "enabled")
        #expect(fields["reasoning_effort"] == nil)
    }

    @Test func aModelWithoutPublishedLevelsJustTurnsThinkingOn() throws {
        // deepseek-v4-pro supports thinking but the catalog lists no levels.
        let fields = try body(model: "deepseek-v4-pro", level: "max")
        let thinking = fields["thinking"] as? [String: String]
        #expect(thinking?["type"] == "enabled")
        #expect(fields["reasoning_effort"] == nil)
    }

    @Test func theThreadPassesItsLevelToTheRequest() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "ok"))])
        let thread = AgentThread(
            sessionID: "s", model: "deepseek-flash",
            thinkingLevel: "low", provider: provider, tools: []
        )
        for await _ in thread.send("hi") {}
        #expect(provider.requests.count == 1)
        #expect(provider.requests[0].thinkingLevel == "low")

        thread.setThinkingLevel("off")
        for await _ in thread.send("again") {}
        #expect(provider.requests.last?.thinkingLevel == "off")
        #expect(thread.snapshot().thinkingLevel == "off")
    }
}
