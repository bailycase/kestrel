#if os(macOS)
import Foundation
import Testing
@testable import AgentCore

struct ResponsesPrefixTests {
    @Test func replayMatchesFreshEncodingAcrossNativeCallsAndEnvelopeChanges() throws {
        let speed = ServiceTierSetting()
        let p = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: speed)
        let scoped = try #require(p.forAppendOnlyRun() as? OpenAIResponsesProvider)
        let image = ImageAttachment(data: "YWJj", mimeType: "image/png")
        var request = ChatRequest(model: "test", systemPrompt: "café", messages: [.user(String(repeating: "\n\"]}🐦/", count: 1024))])
        var call = AssistantTurn()
        call.responsesOutput = [["type": .string("reasoning"), "encrypted_content": .string("opaque")], ["type": .string("custom_tool_call"), "call_id": .string("x"), "input": .string("return 2")]]
        let turns: [Message] = [.assistant(call), .tool(.init(callID: "x", name: "codemode", content: "2", isError: false, images: [image])),
                                .assistant(.init()), .userImages(text: "test", images: [image]), .assistant(.init(text: "legacy"))]
        for message in turns {
            #expect(try scoped.requestBody(request) == p.requestBody(request))
            request.messages.append(message)
            #expect(try scoped.requestBody(request) == p.requestBody(request))
        }
        request.thinkingLevel = "low"
        speed.isFast = true
        #expect(try scoped.requestBody(request) == p.requestBody(request))
        request.systemPrompt = "cafe\u{301}"
        #expect(try scoped.requestBody(request) == p.requestBody(request))
        request.messages = [.user("compacted")]
        #expect(try scoped.requestBody(request) == p.requestBody(request))
        request.messages = [.user(String(repeating: "a", count: 2 << 20))]
        #expect(try scoped.requestBody(request) == p.requestBody(request))
        request.messages = [.user("not retained")]
        #expect(try scoped.requestBody(request) == p.requestBody(request))
    }

    @Test func longHistory() throws {
        let p = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared)
        let scoped = try #require(p.forAppendOnlyRun() as? OpenAIResponsesProvider)
        var request = ChatRequest(model: "test", messages: [])
        for n in 0..<500 {
            request.messages.append(.user("question \(n)"))
            request.messages.append(.assistant(.init(text: String(repeating: "abcd/ ", count: 100))))
        }
        var timings = [[Double](), [Double]()]
        let rounds = ProcessInfo.processInfo.environment["PROFILE_PREFIX"] == nil ? 3 : 101
        for i in 0..<rounds {
            request.messages.append(.user("follow up \(i)"))
            var bodies = [Data(), Data()]
            for j in [i % 2, 1 - (i % 2)] {
                let start = DispatchTime.now().uptimeNanoseconds
                bodies[j] = try (j == 0 ? p : scoped).requestBody(request)
                timings[j].append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            #expect(bodies[0] == bodies[1])
            if i == 0 && rounds > 3 { print("bytes", bodies[0].count, "cold", timings) }
        }
        if rounds > 3 { for t in timings { let v = t.dropFirst().sorted(); print("median, p90",v[49],v[89]) } }
    }
}
#endif
