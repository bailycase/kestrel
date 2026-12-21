#if os(macOS)
import Foundation
import Testing
@testable import AgentCore

/// Prompt caching as pi does it: a stable per-conversation key for OpenAI, and moving
/// `cache_control` breakpoints for Anthropic. Every turn must keep the earlier prompt bytes.
@Suite("Prompt caching", .serialized)
struct PromptCacheTests {
    private static let tools = [
        ToolDefinition(name: "read", description: "Read a file", parameters: [
            "type": .string("object"), "required": [.string("path")],
            "properties": ["path": ["type": .string("string"), "description": .string("File")]],
        ]),
        ToolDefinition(name: "write", description: "Write a file", parameters: [
            "type": .string("object"), "properties": ["path": ["type": .string("string")], "text": ["type": .string("string")]],
        ]),
    ]

    private static let turns: [[Message]] = {
        let first: [Message] = [.user("Read the notes")]
        let call = ToolCall(id: "toolu_1", name: "read", arguments: #"{"path":"notes.md","z":1,"a":2}"#)
        let second = first + [.assistant(.init(text: "Reading", toolCalls: [call], finishReason: .toolCalls)),
                              .tool(.init(callID: "toolu_1", name: "read", content: "notes", isError: false))]
        let third = second + [.assistant(.init(text: "Done")), .user("Now summarise")]
        return [first, second, third]
    }()

    private static func request(_ messages: [Message]) -> ChatRequest {
        ChatRequest(model: "fixture-model", systemPrompt: "Use the local tools", messages: messages, tools: tools,
                    thinkingLevel: "medium")
    }

    // MARK: OpenAI Responses (ChatGPT plan route)

    @Test func responsesSendTheConversationKeyOnEveryTurnAndKeepThePrefix() throws {
        let provider = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: .init(fast: false),
                                               conversation: "session-1")
        var previous: Data?
        for messages in Self.turns {
            let data = try provider.requestBody(Self.request(messages))
            let body = try JSONValue.parse(data)
            #expect(body["prompt_cache_key"] == .string("session-1"))
            // The plan route rejects a retention field, as pi notes.
            #expect(body["prompt_cache_retention"] == nil && body["instructions"] == nil)
            guard case .array(let input) = body["input"] else { throw Failure.shape }
            #expect(input.first == ["role": .string("developer"), "content": .string("Use the local tools")])
            if let previous {
                // Sorted keys put `input` first: the whole earlier input is a byte prefix of this turn.
                let earlier = try Self.inputPrefix(previous)
                #expect(data.starts(with: earlier))
            }
            previous = data
        }
        // Another provider for the same session (a restarted process) writes the same bytes.
        let again = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: .init(fast: false),
                                            conversation: "session-1")
        #expect(try again.requestBody(Self.request(Self.turns[2])) == previous)
    }

    @Test func responsesKeyIsClampedAndCanBeTurnedOff() throws {
        let long = String(repeating: "é", count: 80)
        let clamped = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: .init(fast: false),
                                              conversation: long)
        let body = try JSONValue.parse(clamped.requestBody(Self.request(Self.turns[0])))
        #expect(body["prompt_cache_key"] == .string(String(repeating: "é", count: 64)))
        #expect(PromptCacheRetention.headerValue(long) == nil)
        #expect(PromptCacheRetention.headerValue("abc-123") == "abc-123")

        let off = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: .init(fast: false),
                                          conversation: "session-1", retention: .none)
        #expect(try JSONValue.parse(off.requestBody(Self.request(Self.turns[0])))["prompt_cache_key"] == nil)
        let long24 = OpenAIResponsesProvider(accessToken: { "unused" }, session: .shared, speed: .init(fast: false),
                                             conversation: "session-1", retention: .long)
        let longBody = try JSONValue.parse(long24.requestBody(Self.request(Self.turns[0])))
        #expect(longBody["prompt_cache_key"] == .string("session-1") && longBody["prompt_cache_retention"] == nil)

        #expect(PromptCacheRetention.from([:]) == .short)
        #expect(PromptCacheRetention.from(["KESTREL_CACHE_RETENTION": "LONG"]) == .long)
        #expect(PromptCacheRetention.from(["KESTREL_CACHE_RETENTION": "none"]) == .none)
        #expect(PromptCacheRetention.from(["KESTREL_CACHE_RETENTION": "forever"]) == .short)
    }

    @Test func responsesSendTheSessionHeaders() async throws {
        let session = CaptureProtocol.session(reply: #"{"type":"response.completed","response":{"status":"completed","output":[]}}"#)
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session,
                                               speed: .init(fast: false), conversation: "session-1")
        for try await _ in provider.stream(Self.request(Self.turns[0])) {}
        let sent = try #require(CaptureProtocol.requests().first)
        #expect(sent.value(forHTTPHeaderField: "session-id") == "session-1")
        #expect(sent.value(forHTTPHeaderField: "x-client-request-id") == "session-1")
    }

    // MARK: Chat Completions

    @Test func chatCompletionsSendTheKeyOnlyToOpenAI() throws {
        func body(_ base: String, retention: PromptCacheRetention = .short) throws -> JSONValue {
            var provider = OpenAIProvider(baseURL: URL(string: base)!, apiKey: "fixture", providerID: nil)
            provider.promptCacheKey = "session-1"
            provider.promptCacheRetention = retention
            return try JSONValue.parse(try #require(provider.makeURLRequest(Self.request(Self.turns[0])).httpBody))
        }
        let openAI = try body("https://api.openai.com/v1")
        #expect(openAI["prompt_cache_key"] == .string("session-1") && openAI["prompt_cache_retention"] == nil)
        #expect(try body("https://api.openai.com/v1", retention: .long)["prompt_cache_retention"] == .string("24h"))
        #expect(try body("https://api.openai.com/v1", retention: .none)["prompt_cache_key"] == nil)
        for other in ["https://api.deepseek.com", "https://api.moonshot.ai/v1", "https://example.org/v1",
                      "http://localhost:8080/v1"] {
            let compatible = try body(other, retention: .long)
            #expect(compatible["prompt_cache_key"] == nil && compatible["prompt_cache_retention"] == nil)
        }
        // Without a session the provider still keeps one key for its whole life.
        let fresh = OpenAIProvider(baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "fixture", providerID: nil)
        let one = try JSONValue.parse(try #require(fresh.makeURLRequest(Self.request(Self.turns[0])).httpBody))
        let two = try JSONValue.parse(try #require(fresh.makeURLRequest(Self.request(Self.turns[2])).httpBody))
        #expect(one["prompt_cache_key"] != nil && one["prompt_cache_key"] == two["prompt_cache_key"])
    }

    @Test func chatCompletionsWarmPrefixKeepsTheKey() async throws {
        let session = CaptureProtocol.session(reply: #"{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#)
        defer { session.invalidateAndCancel() }
        var provider = OpenAIProvider(baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "fixture", session: session)
        provider.promptCacheKey = "session-1"
        // Large enough for the append-only encoder to reuse the first body.
        var request = Self.request(Self.turns[0])
        request.systemPrompt = String(repeating: "Prompt caching keeps this prefix. ", count: 1_200)
        let run = provider.forAppendOnlyRun(reusing: nil)
        for messages in Self.turns {
            request.messages = messages
            for try await _ in run.stream(request) {}
        }
        let bodies = CaptureProtocol.requests().compactMap(\.httpBody)
        #expect(bodies.count == 3)
        for (index, body) in bodies.enumerated() {
            #expect(try JSONValue.parse(body)["prompt_cache_key"] == .string("session-1"))
            if index > 0 {
                let earlier = bodies[index - 1]
                let end = try #require(earlier.range(of: Data(#"],"model":"#.utf8), options: .backwards))
                #expect(body.starts(with: earlier[..<end.lowerBound]))
            }
        }
        // The reused bytes are what a fresh encoding writes.
        var fresh = OpenAIProvider(baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "fixture", session: session)
        fresh.promptCacheKey = "session-1"
        #expect(try fresh.makeURLRequest(request).httpBody == bodies.last)
    }

    // MARK: Anthropic

    private static func anthropic(_ retention: PromptCacheRetention = .short) -> AnthropicProvider {
        AnthropicProvider(credential: { AnthropicCredential(token: "unused") }, session: .shared, retention: retention)
    }

    private static func marks(_ data: Data) -> Int {
        String(decoding: data, as: UTF8.self).components(separatedBy: "\"cache_control\"").count - 1
    }

    @Test func anthropicMarksSystemToolsAndTheNewestMessage() throws {
        let provider = Self.anthropic()
        let ephemeral: JSONValue = ["type": .string("ephemeral")]
        var previous: JSONValue?
        for (turn, messages) in Self.turns.enumerated() {
            let data = try provider.requestBody(Self.request(messages), systemPrefix: "Fixture prefix")
            #expect(Self.marks(data) == AnthropicProvider.maximumBreakpoints)
            let body = try JSONValue.parse(data)
            guard case .array(let system) = body["system"], case .array(let tools) = body["tools"],
                  case .array(let wire) = body["messages"] else { throw Failure.shape }
            #expect(system.count == 2 && system.allSatisfy { $0["cache_control"] == ephemeral })
            #expect(tools.first?["cache_control"] == nil && tools.last?["cache_control"] == ephemeral)
            guard case .array(let blocks) = wire.last?["content"] else { throw Failure.shape }
            #expect(wire.last?["role"] == .string("user") && blocks.last?["cache_control"] == ephemeral)
            #expect(blocks.last?["type"] == .string(turn == 1 ? "tool_result" : "text"))
            // Only the newest message carries a mark; everything earlier is the unmarked transcript.
            let unmarked = Self.stripMarks(.array(wire))
            #expect(Self.marks(try JSONEncoder().encode(Array(wire.dropLast()))) == 0)
            if let previous, case .array(let earlier) = previous, case .array(let now) = unmarked {
                #expect(Array(now.prefix(earlier.count)) == earlier)
            }
            previous = unmarked
        }
        // System and tools are the same bytes on every turn.
        let one = try JSONValue.parse(provider.requestBody(Self.request(Self.turns[0]), systemPrefix: "Fixture prefix"))
        let three = try JSONValue.parse(provider.requestBody(Self.request(Self.turns[2]), systemPrefix: "Fixture prefix"))
        #expect(one["system"] == three["system"] && one["tools"] == three["tools"])
    }

    @Test func anthropicStaysWithinFourBreakpointsAndHonoursRetention() throws {
        // Without a prefix there are three; an assistant-final transcript gets no message mark.
        let plain = try Self.anthropic().requestBody(Self.request(Self.turns[2]), systemPrefix: nil)
        #expect(Self.marks(plain) == 3)
        var trailing = Self.request(Self.turns[2])
        trailing.messages.append(.assistant(.init(text: "Prefilled")))
        #expect(Self.marks(try Self.anthropic().requestBody(trailing, systemPrefix: "P")) == 3)
        var bare = Self.request(Self.turns[0])
        bare.tools = []
        bare.systemPrompt = nil
        #expect(Self.marks(try Self.anthropic().requestBody(bare, systemPrefix: nil)) == 1)
        // The prefix equal to the prompt is one block, not two.
        #expect(Self.marks(try Self.anthropic().requestBody(Self.request(Self.turns[0]), systemPrefix: "Use the local tools")) == 3)

        let long = try JSONValue.parse(Self.anthropic(.long).requestBody(Self.request(Self.turns[1]), systemPrefix: "P"))
        guard case .array(let system) = long["system"] else { throw Failure.shape }
        #expect(system.first?["cache_control"] == ["type": .string("ephemeral"), "ttl": .string("1h")])
        #expect(Self.marks(try Self.anthropic(.none).requestBody(Self.request(Self.turns[1]), systemPrefix: "P")) == 0)

        // Images and tool results with images keep the mark on the last block.
        let image = ImageAttachment(data: "aGk=", mimeType: "image/png")
        var pictured = Self.request([.userImages(text: "look", images: [image])])
        pictured.tools = []
        let body = try JSONValue.parse(Self.anthropic().requestBody(pictured, systemPrefix: nil))
        guard case .array(let wire) = body["messages"], case .array(let blocks) = wire.last?["content"] else { throw Failure.shape }
        #expect(blocks.last?["type"] == .string("image") && blocks.last?["cache_control"] != nil)
        #expect(blocks.first?["cache_control"] == nil)
    }

    @Test func anthropicBodiesAreStableAcrossProviders() throws {
        let request = Self.request(Self.turns[2])
        let first = try Self.anthropic().requestBody(request, systemPrefix: "P")
        #expect(try Self.anthropic().requestBody(request, systemPrefix: "P") == first)
        let text = String(decoding: first, as: UTF8.self)
        // Sorted keys: a tool schema always encodes in one order.
        #expect(text.contains(#""input_schema":{"properties":{"path":{"description":"File","type":"string"}},"required":["path"],"type":"object"}"#))
    }

    // MARK: Helpers

    private enum Failure: Error { case shape }

    private static func inputPrefix(_ data: Data) throws -> Data {
        // The input array is first; its closing bracket precedes the next key.
        let end = try #require(data.range(of: Data(#"],"model":"#.utf8), options: .backwards))
        #expect(data.starts(with: Data(#"{"input":["#.utf8)))
        return data[..<end.lowerBound]
    }

    private static func stripMarks(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(var object):
            object["cache_control"] = nil
            return .object(object.mapValues(stripMarks))
        case .array(let array): return .array(array.map(stripMarks))
        default: return value
        }
    }
}

private final class CaptureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var captured: [URLRequest] = []
    nonisolated(unsafe) private static var reply = ""

    static func session(reply: String) -> URLSession {
        lock.withLock {
            captured = []
            Self.reply = reply
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptureProtocol.self]
        return URLSession(configuration: config)
    }

    static func requests() -> [URLRequest] { lock.withLock { captured } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var copy = request
        if copy.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                let read = stream.read(&buffer, maxLength: buffer.count)
                guard read > 0 else { break }
                body.append(contentsOf: buffer[..<read])
            }
            copy.httpBody = body
        }
        let reply = Self.lock.withLock {
            Self.captured.append(copy)
            return Self.reply
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("data: \(reply)\n\ndata: [DONE]\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
