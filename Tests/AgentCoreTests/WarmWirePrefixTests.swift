import Foundation
import Testing
@testable import AgentCore

#if os(macOS)
private final class WarmWireFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [Data] = []
    nonisolated(unsafe) private static var responses: [Reply] = []

    enum Reply: Sendable {
        case text(String), tool, error(Int, String)
    }

    static func prepare(_ replies: [Reply]) {
        lock.withLock {
            bodies = []
            responses = replies
        }
    }

    static func requests() -> [Data] { lock.withLock { bodies } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "wire-prefix.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 16384)
            while true {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(contentsOf: buffer[..<read])
            }
        }
        let reply = Self.lock.withLock {
            let index = Self.bodies.count
            Self.bodies.append(body)
            return Self.responses.indices.contains(index) ? Self.responses[index] : .error(401, "unexpected request")
        }
        let (status, type, data): (Int, String, Data)
        switch reply {
        case .text(let text):
            let delta = try! JSONSerialization.data(withJSONObject: ["content": text])
            status = 200
            type = "text/event-stream"
            data = Data("data: {\"choices\":[{\"delta\":\(String(decoding: delta, as: UTF8.self)),\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)
        case .tool:
            status = 200
            type = "text/event-stream"
            data = Data((#"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"fixture_tool","arguments":"{}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":16384,"completion_tokens":16}}"# + "\n\ndata: [DONE]\n\n").utf8)
        case .error(let code, let message):
            status = code
            type = "application/json"
            data = Data(message.utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class MutableDefinition: Tool, @unchecked Sendable {
    private let lock = NSLock()
    private var detail = "\u{00e9}"
    var name: String { "fixture_tool" }
    var description: String { lock.withLock { detail } }
    var parameters: JSONValue { ["type": .string("object")] }
    func replaceDefinition() { lock.withLock { detail = "e\u{0301}" } }
    func call(arguments: JSONValue) async throws -> ToolOutput { .text("fixture") }
}

@Suite(.serialized)
struct WarmWirePrefixTests {
    private func fixtureSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WarmWireFixture.self]
        return URLSession(configuration: configuration)
    }

    private func requestBody(_ provider: OpenAIProvider, messages: [Message], tools: [ToolDefinition],
                             model: String = "fixture", thinking: String = "off") throws -> Data {
        try #require(provider.makeURLRequest(ChatRequest(model: model, systemPrompt: AgentLoop.defaultSystemPrompt,
                                                         messages: messages, tools: tools, thinkingLevel: thinking)).httpBody)
    }

    private func run(_ thread: AgentThread, _ input: String) async throws -> RunResult {
        var result: RunResult?
        for await event in thread.send(input) {
            if case .runFinished(let value) = event { result = value }
        }
        let finished = try #require(result)
        #expect(finished.failure == nil)
        return finished
    }

    @Test func warmRequestsPreserveSchemaChangesAndCompactedHistory() async throws {
        WarmWireFixture.prepare(Array(repeating: .text("fixture response"), count: 7))
        defer { WarmWireFixture.prepare([]) }
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let tool = MutableDefinition()
        let speed = ServiceTierSetting()
        var provider = OpenAIProvider(baseURL: URL(string: "https://wire-prefix.invalid")!, apiKey: "fixture", session: session)
        provider.speed = speed
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wire-prefix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = try SessionStore.path(in: root, id: "fixture")
        let thread = AgentThread(sessionID: "fixture", session: try SessionStore(url: journal, id: "fixture", workingDirectory: root),
                                 model: "fixture", thinkingLevel: "off", provider: provider, tools: [tool])
        func expectRequest(_ input: String) async throws -> Data {
            let expected = try requestBody(provider, messages: thread.messages() + [.user(input)], tools: [tool.definition])
            let finished = try await run(thread, input)
            #expect(finished.text == "fixture response")
            return expected
        }
        let first = try await expectRequest(String(repeating: "source/\u{03c0}\n", count: 7000))
        let second = try await expectRequest("same schema")
        tool.replaceDefinition()
        let third = try await expectRequest("same tool, new UTF-8 spelling")
        #expect(WarmWireFixture.requests() == [first, second, third])

        // The next prompt after this checkpoint has six messages, more than
        // the cached five, so a length check alone cannot detect the rewrite.
        let retained = Array(thread.messages().suffix(4))
        let compaction = try await thread.compact(instructions: nil)
        #expect(compaction.summary == "fixture response")
        #expect(thread.messages() == [.user("[Summary of the earlier conversation]\nfixture response")] + retained)
        let fourth = try await expectRequest("after compaction")
        #expect(WarmWireFixture.requests().count == 5)
        #expect(WarmWireFixture.requests().last == fourth)
        thread.setModel("other-fixture")
        thread.setThinkingLevel("high")
        let fifth = try requestBody(provider, messages: thread.messages() + [.user("new options")],
                                    tools: [tool.definition], model: "other-fixture", thinking: "high")
        _ = try await run(thread, "new options")
        #expect(WarmWireFixture.requests().last == fifth)
        // A speed change reaches the next request, not a cached envelope.
        speed.isFast = true
        let sixth = try requestBody(provider, messages: thread.messages() + [.user("faster")],
                                    tools: [tool.definition], model: "other-fixture", thinking: "high")
        _ = try await run(thread, "faster")
        #expect(WarmWireFixture.requests().last == sixth)
        #expect(String(decoding: sixth, as: UTF8.self).contains(#""service_tier":"priority""#))
        #expect(try SessionStore.read(at: journal).context == thread.messages())
    }

    @Test(arguments: [false, true]) func compactedWarmRunsAndRetriesPreserveWireHistory(overflow: Bool) async throws {
        WarmWireFixture.prepare([.text("ready"), .error(503, "try again"),
                                 overflow ? .error(400, "context length exceeded") : .tool,
                                 .text("older work complete"), .text("done"), .text("verified")])
        defer { WarmWireFixture.prepare([]) }
        let session = fixtureSession()
        defer { session.invalidateAndCancel() }
        let provider = OpenAIProvider(baseURL: URL(string: "https://wire-prefix.invalid")!, apiKey: "fixture", session: session)
        let tool = MutableDefinition()
        let thread = AgentThread(sessionID: "compact", model: "fixture", thinkingLevel: "off", provider: provider,
                                 tools: [tool], compaction: .init(thresholdTokens: 1000, keepRecentMessages: 2))
        let large = String(repeating: "old source\n", count: 7000)
        let ready = try await run(thread, large)
        #expect(ready.text == "ready")
        let warm = try requestBody(provider, messages: thread.messages() + [.user("edit")], tools: [tool.definition])
        let completed = try await run(thread, "edit")
        #expect(completed.stats.compactions == 1)
        #expect(completed.stats.retries == 1)
        #expect(completed.text == "done")
        var compacted: [Message] = [.user("[Summary of the earlier conversation]\nolder work complete"), .user("edit")]
        if !overflow {
            compacted += [.assistant(.init(toolCalls: [.init(id: "call_1", name: tool.name, arguments: "{}")],
                                          finishReason: .toolCalls)),
                          .tool(.init(callID: "call_1", name: tool.name, content: "fixture", isError: false))]
        }
        let expectedCompacted = try requestBody(provider, messages: compacted, tools: [tool.definition])
        let expectedNext = try requestBody(provider, messages: compacted + [.assistant(.init(text: "done")), .user("finish")],
                                           tools: [tool.definition])
        let final = try await run(thread, "finish")
        #expect(final.text == "verified")
        let seen = WarmWireFixture.requests()
        try #require(seen.count == 6)
        #expect(seen[1] == warm)
        #expect(seen[2] == warm)
        #expect(seen[4] == expectedCompacted)
        #expect(seen[5] == expectedNext)
    }
}
#endif
