#if os(macOS)
import Foundation
import Testing
@testable import AgentCore

@Suite("Anthropic credential helper", .serialized)
struct AnthropicCredentialTests {
    @Test func decodesARepliesFieldsAndRefusesUnsafeOnes() throws {
        let full = try AnthropicCredential.decode(Data(#"{"token":"fixture-token","expiresAt":4102444800,"headers":{"anthropic-beta":"fixture-beta"},"systemPrefix":"Prefix"}"#.utf8))
        #expect(full.token == "fixture-token" && full.headers == ["anthropic-beta": "fixture-beta"])
        #expect(full.systemPrefix == "Prefix" && full.expiresAt == Date(timeIntervalSince1970: 4_102_444_800))
        let bare = try AnthropicCredential.decode(Data(#"{"token":"fixture-token"}"#.utf8))
        #expect(bare.headers.isEmpty && bare.systemPrefix == nil && bare.expiresAt == nil)
        for reply in [#"{}"#, #"{"token":""}"#, #"{"token":"has space"}"#, #"[]"#, "not json",
                      #"{"token":"t","headers":{"Authorization":"Bearer other"}}"#,
                      #"{"token":"t","headers":{"x-api-key":"other"}}"#,
                      #"{"token":"t","headers":{"Host":"other.example"}}"#,
                      #"{"token":"t","headers":{"bad name":"v"}}"#,
                      #"{"token":"t","headers":{"x-note":"line\nbreak"}}"#,
                      #"{"token":"t","expiresAt":"soon"}"#] {
            #expect(throws: AnthropicError.self, "\(reply)") { _ = try AnthropicCredential.decode(Data(reply.utf8)) }
        }
    }

    @Test func runsTheHelperAndReusesAnUnexpiredCredential() async throws {
        let directory = scratchDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let calls = directory.appendingPathComponent("calls")
        let path = try writeHelper(in: directory, """
            #!/bin/sh
            case "$1" in
              token) echo run >> '\(calls.path)'; echo '{"token":"fixture-token","expiresAt":4102444800,"headers":{"anthropic-beta":"fixture-beta"}}';;
              status) exit 0;;
              *) exit 64;;
            esac
            """)
        let helper = try #require(AnthropicCredentialHelper.installed(environment: [AnthropicCredentialHelper.environmentKey: path]))
        #expect(await helper.ready())
        let first = try await helper.credential()
        let second = try await helper.credential()
        #expect(first == second && first.token == "fixture-token" && first.headers == ["anthropic-beta": "fixture-beta"])
        #expect(try String(contentsOf: calls, encoding: .utf8) == "run\n")
    }

    @Test func aFailingHelperIsAnAuthenticationErrorWithItsReason() async throws {
        let directory = scratchDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = try writeHelper(in: directory, "#!/bin/sh\necho 'Sign in first.' >&2\nexit 1\n")
        let helper = try #require(AnthropicCredentialHelper.installed(environment: [AnthropicCredentialHelper.environmentKey: path]))
        #expect(await helper.ready() == false)
        do {
            _ = try await helper.credential()
            Issue.record("expected an authentication failure")
        } catch ProviderError.unauthorized(let status, let body) {
            #expect(status == 401 && body == "Sign in first.")
        }
    }

    @Test func ignoresAHelperOthersCanWriteOrThatIsMissing() throws {
        let directory = scratchDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = AnthropicCredentialHelper.environmentKey
        let path = try writeHelper(in: directory, "#!/bin/sh\nexit 0\n")
        #expect(AnthropicCredentialHelper.installed(environment: [key: path]) != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: path)
        #expect(AnthropicCredentialHelper.installed(environment: [key: path]) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        #expect(AnthropicCredentialHelper.installed(environment: [key: path]) == nil)
        #expect(AnthropicCredentialHelper.installed(environment: [key: directory.appendingPathComponent("absent").path]) == nil)
        #expect(AnthropicCredentialHelper.installed(environment: [key: directory.path]) == nil)
    }

    @Test func sendsTheCredentialsHeadersAndPrefixAndReplaysBlocks() async throws {
        let session = fixtureSession { request in
            #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access")
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "fixture-beta")
            #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
            let body = try JSONValue.parse(try requestBodyData(request))
            #expect(body["model"] == .string("claude-sonnet-4-5"))
            #expect(body["stream"] == .bool(true))
            #expect(body["max_tokens"]?.intValue == 16_384)
            guard case .array(let system) = body["system"], case .array(let tools) = body["tools"] else {
                throw AnthropicFixtureError.unexpectedRequest
            }
            #expect(system.count == 2 && system.first?["text"] == .string("Fixture prefix"))
            #expect(system.last?["text"] == .string("Use local tools"))
            #expect(tools.first?["name"] == .string("echo"))
            #expect(tools.first?["input_schema"]?["type"] == .string("object"))
            return .events([
                #"{"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":4,"cache_creation_input_tokens":2,"cache_creation":{"ephemeral_1h_input_tokens":1,"ephemeral_5m_input_tokens":1}}}}"#,
                #"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
                #"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan"}}"#,
                #"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-1"}}"#,
                #"{"type":"content_block_stop","index":0}"#,
                #"{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
                #"{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello"}}"#,
                #"{"type":"content_block_stop","index":1}"#,
                #"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"tool-1","name":"echo","input":{}}}"#,
                #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"text\":"}}"#,
                #"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"hi\"}"}}"#,
                #"{"type":"content_block_stop","index":2}"#,
                #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":8}}"#,
                #"{"type":"message_stop"}"#,
            ])
        }
        defer { session.invalidateAndCancel() }
        let provider = AnthropicProvider(credential: {
            AnthropicCredential(token: "fixture-access", headers: ["anthropic-beta": "fixture-beta"], systemPrefix: "Fixture prefix")
        }, session: session)
        let echo = EchoDefinition()
        let request = ChatRequest(model: "claude-sonnet-4-5", systemPrompt: "Use local tools",
                                  messages: [.user("run")], tools: [echo.definition])
        var events: [ProviderEvent] = []
        for try await event in provider.stream(request) { events.append(event) }
        guard case .done(let turn, let usage)? = events.last else {
            Issue.record("missing terminal event")
            return
        }
        #expect(turn.text == "Hello" && turn.reasoning == "plan")
        #expect(turn.finishReason == .toolCalls)
        #expect(turn.toolCalls == [ToolCall(id: "tool-1", name: "echo", arguments: #"{"text":"hi"}"#)])
        #expect(usage == Usage(inputTokens: 16, outputTokens: 8, cacheHitTokens: 4, cacheWriteTokens: 2, longCacheWriteTokens: 1))
        #expect(turn.anthropicOutput?.contains { $0["type"] == .string("thinking") && $0["signature"] == .string("sig-1") } == true)
        #expect(events.contains { if case .reasoningDelta("plan") = $0 { true } else { false } })

        let replayed = AnthropicProvider.wireMessages([
            .user("run"), .assistant(turn),
            .tool(ToolMessage(callID: "tool-1", name: "echo", content: "result", isError: false)),
        ])
        #expect(replayed.count == 3)
        #expect(replayed[1]["role"] == .string("assistant"))
        #expect(replayed[2]["role"] == .string("user"))
        guard case .array(let toolResultBlocks) = replayed[2]["content"] else {
            Issue.record("missing tool result")
            return
        }
        #expect(toolResultBlocks.first?["type"] == .string("tool_result"))
        #expect(toolResultBlocks.first?["tool_use_id"] == .string("tool-1"))
    }

    /// Anthropic answers 400 to an error result holding an image, and the history would repeat it on every turn.
    @Test func aFailedResultWithAnImageIsNotSentAsAnError() {
        func block(_ images: [ImageAttachment]?) -> JSONValue? {
            let wire = AnthropicProvider.wireMessages([
                .tool(ToolMessage(callID: "tool-1", name: "shot", content: "It failed", isError: true, images: images)),
            ])
            guard case .array(let blocks)? = wire.first?["content"] else { return nil }
            return blocks.first
        }
        #expect(block(nil)?["is_error"] == .bool(true))
        let shown = block([ImageAttachment(data: "aGk=", mimeType: "image/png")])
        #expect(shown?["is_error"] == nil)
        guard case .array(let content)? = shown?["content"] else { Issue.record("missing content"); return }
        #expect(content.count == 2 && content[0]["text"] == .string("It failed") && content[1]["type"] == .string("image"))
    }

    @Test func mapsErrorsAndSendsNothingWithoutACredential() async {
        let overflow = AnthropicProvider.responseError(
            body: Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 205000 tokens > 200000 maximum"}}"#.utf8),
            status: 400
        )
        if case .contextOverflow = overflow {} else { Issue.record("expected context overflow") }
        let unauthorized = AnthropicProvider.responseError(
            body: Data(#"{"type":"error","error":{"type":"authentication_error","message":"OAuth token expired"}}"#.utf8),
            status: 401
        )
        if case .unauthorized(_, let body) = unauthorized {
            #expect(body.contains("kestrel login anthropic"))
        } else { Issue.record("expected unauthorized") }

        let session = fixtureSession { _ in
            Issue.record("an unauthenticated request must not be sent")
            throw AnthropicFixtureError.unexpectedRequest
        }
        defer { session.invalidateAndCancel() }
        do {
            for try await _ in AnthropicProvider(credential: {
                throw ProviderError.unauthorized(status: 401, body: AnthropicCredentialHelper.missing)
            }, session: session).stream(.init(model: "claude-sonnet-4-5", messages: [.user("hi")])) {}
            Issue.record("expected authentication failure")
        } catch ProviderError.unauthorized(_, let body) {
            #expect(body.contains("ANTHROPIC_API_KEY"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func omitsTheSystemFieldWithoutAPrefixOrPrompt() async throws {
        let session = fixtureSession { request in
            let body = try JSONValue.parse(try requestBodyData(request))
            #expect(body["system"] == nil)
            #expect(request.value(forHTTPHeaderField: "anthropic-beta") == nil)
            return .events([#"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}"#,
                            #"{"type":"message_stop"}"#])
        }
        defer { session.invalidateAndCancel() }
        let provider = AnthropicProvider(credential: { AnthropicCredential(token: "fixture-access") }, session: session)
        for try await _ in provider.stream(.init(model: "claude-sonnet-4-5", messages: [.user("hi")])) {}
    }
}

private struct EchoDefinition {
    let definition = ToolDefinition(name: "echo", description: "echo",
                                    parameters: ["type": .string("object"),
                                                 "properties": ["text": ["type": .string("string")]]])
}

/// Writes an executable helper script only this user can write, and returns its path.
private func writeHelper(in directory: URL, _ script: String) throws -> String {
    let url = directory.appendingPathComponent("anthropic")
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url.path
}

private func scratchDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("anthropic-fixture-\(UUID().uuidString)")
}

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let mutex = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { mutex.withLock { value } }
    @discardableResult func mutate<T>(_ update: (inout Value) -> T) -> T { mutex.withLock { update(&value) } }
}

private enum AnthropicFixtureError: Error { case unexpectedRequest }

private struct AnthropicReply {
    var status = 200
    var type = "application/json"
    var retryAfter: String?
    let body: Data
    static func json(_ value: Any) throws -> AnthropicReply {
        .init(body: try JSONSerialization.data(withJSONObject: value))
    }
    static func events(_ values: [String]) -> AnthropicReply {
        .init(type: "text/event-stream", body: Data(values.map { "data: \($0)\r\n\r\n" }.joined().utf8))
    }
}

private final class AnthropicFixtureProtocol: URLProtocol, @unchecked Sendable {
    static let response = Locked<(@Sendable (URLRequest) throws -> AnthropicReply)?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.response.read(), let url = request.url else {
                throw AnthropicFixtureError.unexpectedRequest
            }
            let reply = try handler(request)
            var headers = ["Content-Type": reply.type]
            headers["Retry-After"] = reply.retryAfter
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func fixtureSession(_ handler: @escaping @Sendable (URLRequest) throws -> AnthropicReply) -> URLSession {
    AnthropicFixtureProtocol.response.mutate { $0 = handler }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AnthropicFixtureProtocol.self]
    return URLSession(configuration: config)
}

private func requestBodyData(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try #require(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 2048)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count < 0 { throw AnthropicFixtureError.unexpectedRequest }
        if count == 0 { return result }
        result.append(contentsOf: buffer.prefix(count))
    }
}
#endif
