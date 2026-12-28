import Foundation
import Testing
@testable import AgentCore

/// The thinking level has to reach the provider request, and only levels the
/// model publishes become a `reasoning_effort`.
struct ThinkingLevelTests {
    #if os(macOS)
    @Test(arguments: [false, true])
    func responsesNormalizesGenericEffortWithImportedToolHistory(socket: Bool) throws {
        let provider = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, fast: true)
        let call = ToolCall(id: "gemini_1", name: "read", arguments: "{}")
        var request = ChatRequest(model: "fixture-model", messages: [
            .user("Read a file"),
            .assistant(.init(toolCalls: [call], finishReason: .toolCalls)),
            .tool(.init(callID: call.id, name: call.name, content: "ok", isError: false))
        ])
        let levels: [(String?, String?)] = [
            (nil, nil), ("", nil), ("auto", nil), ("off", "none"),
            ("none", "none"), ("minimal", "minimal"), ("low", "low"),
            ("medium", "medium"), ("high", "high"), (" MAX ", "xhigh"), ("xhigh", "xhigh")
        ]
        for (level, effort) in levels {
            request.thinkingLevel = level
            let body = try JSONValue.parse(provider.requestBody(request, socket: socket))
            #expect(body["reasoning"] == effort.map { ["effort": JSONValue.string($0)] })
            #expect(body["service_tier"] == .string("priority"))
            guard case .array(let items) = body["input"], items.count == 3 else {
                Issue.record("Expected a user message, call and result")
                return
            }
            #expect(items[1]["type"] == .string("function_call"))
            #expect(items[1]["call_id"] == .string(call.id))
            #expect(items[2]["type"] == .string("function_call_output"))
            #expect(items[2]["call_id"] == .string(call.id))
        }
    }

    @Test(arguments: [false, true])
    func responsesAstraOmitsUnsupportedEfforts(socket: Bool) throws {
        let provider = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared)
        var request = ChatRequest(model: "gpt-6.3-astra", messages: [.user("hi")])
        let levels: [(String?, String?)] = [
            (nil, nil), ("", nil), ("auto", nil), ("off", nil), ("none", nil), ("minimal", nil),
            ("low", "low"), ("medium", "medium"), ("high", "high"),
            ("xhigh", "xhigh"), (" MAX ", "max")
        ]
        for (level, effort) in levels {
            request.thinkingLevel = level
            let body = try JSONValue.parse(provider.requestBody(request, socket: socket))
            #expect(body["reasoning"] == effort.map { ["effort": JSONValue.string($0)] })
        }
    }
    #endif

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
