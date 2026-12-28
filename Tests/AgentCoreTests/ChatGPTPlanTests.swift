#if os(macOS)
import CryptoKit
import Foundation
import Security
import Testing
@testable import AgentCore
import AgentTools

@Suite("ChatGPT plan", .serialized)
struct ChatGPTPlanTests {
    @Test func registersThenRefreshesOneRotatingTokenAcrossConcurrentClients() async throws {
        let signer = try IdentityFixture()
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let opened = Locked<URL?>(nil)
        let calls = Locked<[String]>([])
        let session = fixtureSession { request in
            let path = try #require(request.url?.path)
            #expect(request.url?.scheme == "https")
            switch path {
            case "/api/accounts/oauth/token":
                #expect(request.url?.host == "auth.openai.com")
                let fields = try formData(request)
                #expect(fields["client_id"] == "oaiapp_fixture")
                #expect(fields["resource"] == "https://api.openai.com/v1")
                let grant = try #require(fields["grant_type"])
                calls.mutate { $0.append(grant) }
                if grant == "authorization_code" {
                    let url = try #require(opened.read())
                    let params = query(url)
                    let verifier = try #require(fields["code_verifier"])
                    #expect(ChatGPTIdentity.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) == params["code_challenge"])
                    #expect(fields["redirect_uri"] == params["redirect_uri"])
                    #expect(fields["code"] == "fixture-code+and&special")
                    let idToken = try signer.token(nonce: #require(params["nonce"]))
                    return try .json(["access_token": "first-access", "refresh_token": "first-refresh", "id_token": idToken,
                                      "token_type": "Bearer", "scope": ChatGPTAccount.scope, "expires_in": 3600])
                }
                #expect(grant == "refresh_token")
                #expect(fields["refresh_token"] == "first-refresh")
                #expect(fields["scope"] == nil)
                return try .json(["access_token": "second-access", "refresh_token": "second-refresh",
                                  "token_type": "Bearer", "scope": ChatGPTAccount.scope, "expires_in": 3600])
            case "/.well-known/jwks.json":
                #expect(request.url?.host == "auth.openai.com")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                return .init(body: signer.jwks)
            case "/v1/models":
                #expect(request.url?.host == "api.openai.com")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer second-access")
                return try .json(["models": [["visibility": "list", "slug": "fixture-model", "display_name": "Fixture Model",
                                              "description": String(repeating: "x", count: 300_000)],
                                             ["visibility": "hidden", "slug": "hidden", "display_name": "Hidden"]]])
            case "/api/accounts/oauth/revoke":
                #expect(request.url?.host == "auth.openai.com")
                let fields = try formData(request)
                #expect(fields["client_id"] == "oaiapp_fixture")
                #expect(fields["token"] == "second-refresh" && fields["token_type_hint"] == "refresh_token")
                return .init(body: Data())
            default: throw FixtureError.unexpectedRequest
            }
        }
        defer { session.invalidateAndCancel() }
        let first = ChatGPTAccount(directory: directory, session: session)
        let status = try await first.signIn { url in
            opened.mutate { $0 = url }
            let params = query(url)
            #expect(url.host == "auth.openai.com" && url.path == "/api/accounts/authorize")
            #expect(params["client_id"] == "dynamic_agent_client" && params["agent_name_hint"] == "Kestrel")
            #expect(params["code_challenge_method"] == "S256")
            #expect(params["state"] != params["nonce"])
            Task {
                do {
                    let redirectURI = try #require(params["redirect_uri"])
                    var redirect = try #require(URLComponents(string: redirectURI))
                    #expect(redirect.host == "127.0.0.1" && redirect.path == "/auth/callback")
                    redirect.queryItems = [URLQueryItem(name: "state", value: "wrong"), URLQueryItem(name: "code", value: "wrong-code")]
                    let (_, rejected) = try await URLSession.shared.data(from: redirect.url!)
                    #expect((rejected as? HTTPURLResponse)?.statusCode == 400)
                    redirect.percentEncodedQuery = "code=fixture-code%2Band%26special&client_id=oaiapp_fixture&state=" + (try #require(params["state"]))
                    let (_, accepted) = try await URLSession.shared.data(from: redirect.url!)
                    #expect((accepted as? HTTPURLResponse)?.statusCode == 200)
                } catch { Issue.record("Browser callback fixture failed: \(error)") }
            }
            return true
        }
        #expect(status.planAuthorized && status.email == "person@example.test")
        let store = ChatGPTAccountStore(directory: directory)
        try await store.locked { state in
            var saved = try #require(state)
            #expect(saved.registration?.clientID == "oaiapp_fixture")
            #expect(saved.hostID == query(try #require(opened.read()))["ext_agent_host_id"])
            saved.tokens?.expiresAt = .distantPast
            let attrs = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("account.json").path)
            #expect(attrs[.posixPermissions] as? Int == 0o600)
            try store.save(saved)
        }
        let reopened = ChatGPTAccount(directory: directory, session: session)
        async let a = first.accessToken()
        async let b = reopened.accessToken()
        #expect(try await [a, b] == ["second-access", "second-access"])
        #expect(calls.read() == ["authorization_code", "refresh_token"])
        #expect(try await reopened.models().map(\.slug) == ["fixture-model"])
        #expect(try await first.signOut())
        await #expect(throws: ProviderError.self) { _ = try await reopened.accessToken() }
        try await store.locked { state in
            #expect(state?.tokens == nil)
            #expect(state?.registration?.clientID == "oaiapp_fixture")
        }
    }

    @Test func rejectsAnUnverifiedIdentityOrCallback() throws {
        let key = try IdentityFixture()
        let forgedKey = try IdentityFixture()
        let jwt = try key.token(nonce: "expected-nonce")
        #expect(try ChatGPTIdentity.verify(jwt, keys: key.jwks, clientID: "oaiapp_fixture", nonce: "expected-nonce").subject == "fixture-subject")
        #expect(throws: ChatGPTError.self) {
            _ = try ChatGPTIdentity.verify(jwt, keys: forgedKey.jwks, clientID: "oaiapp_fixture", nonce: "expected-nonce")
        }
        #expect(throws: ChatGPTError.self) {
            _ = try ChatGPTIdentity.verify(jwt, keys: key.jwks, clientID: "oaiapp_another", nonce: "expected-nonce")
        }
        #expect(throws: ChatGPTError.self) {
            _ = try ChatGPTIdentity.verify(jwt, keys: key.jwks, clientID: "oaiapp_fixture", nonce: "wrong")
        }
        #expect(throws: ChatGPTError.self) {
            _ = try ChatGPTIdentity.verify(jwt, keys: key.jwks, clientID: "oaiapp_fixture", nonce: "expected-nonce", now: .distantFuture)
        }
        let returning = try ChatGPTAuthorization(registration: .init(clientID: "oaiapp_fixture", subject: "fixture-subject"),
                                                  hostID: "urn:uuid:host")
        #expect(query(returning.url(port: 4000))["client_id"] == "oaiapp_fixture")
        #expect(query(returning.url(port: 4000))["agent_name_hint"] == nil)
        let target = "/auth/callback?state=\(returning.state)&code=local-test"
        #expect(try returning.parse(target, port: 4000)?.clientID == "oaiapp_fixture")
        #expect(try returning.parse(target + "&state=\(returning.state)", port: 4000) == nil)
        #expect(throws: ChatGPTError.self) { _ = try returning.parse(target + "&client_id=oaiapp_wrong", port: 4000) }
    }

    @Test func deniedPlanAndReadableCredentialFileNeverSubmitInference() async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatGPTAccountStore(directory: directory)
        try await store.locked { _ in
            var state = ChatGPTAccount.State()
            state.tokens = .init(access: "not-for-inference", refresh: nil, id: nil, scopes: ["openid"],
                                 expiresAt: .distantFuture, earliestRefreshAt: nil)
            state.registration = .init(clientID: "oaiapp_fixture", subject: "fixture-subject")
            try store.save(state)
        }
        let session = fixtureSession { _ in
            Issue.record("A denied grant or unsafe file must not result in a provider request")
            throw FixtureError.unexpectedRequest
        }
        defer { session.invalidateAndCancel() }
        let account = ChatGPTAccount(directory: directory, session: session)
        await #expect(throws: ProviderError.self) { _ = try await account.models() }
        let file = directory.appendingPathComponent("account.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        await #expect(throws: ChatGPTError.self) { _ = try await account.models() }
    }

    @Test(arguments: [false, true]) func nativeRepairReplaysOneToolAndOpaqueReasoningAcrossResume(fast: Bool) async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = try SessionStore.path(in: directory, id: "responses")
        let reasoning: JSONValue = ["type": .string("reasoning"), "id": .string("rs_1"), "summary": [],
                                    "encrypted_content": .string("opaque-fixture")]
        let call: JSONValue = ["type": .string("function_call"), "id": .string("fc_1"), "call_id": .string("call_1"),
                               "namespace": .string("workspace"), "name": .string("echo"),
                               "arguments": .string(#"{"text":"request"}"#), "status": .string("completed")]
        let counter = Locked(0)
        let session = fixtureSession { request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access")
            let body = try JSONValue.parse(requestBody(request))
            #expect(body["service_tier"] == (fast ? JSONValue.string("priority") : nil))
            #expect(body["stream"] == .bool(true) && body["store"] == .bool(false))
            #expect(body["previous_response_id"] == nil)
            #expect(body["model"] == .string("fixture-model"))
            #expect(body["instructions"] == nil)
            guard case .array(let all) = body["input"], case .array(let tools) = body["tools"] else { throw FixtureError.unexpectedRequest }
            // The prompt leads the input, so it starts the cached prefix.
            #expect(all.first == ["role": .string("developer"), "content": .string("Use the local tools")])
            let items = Array(all.dropFirst())
            #expect(tools.count == 1 && tools.first?["name"] == .string("workspace"))
            let i = counter.mutate { $0 += 1; return $0 }
            switch i {
            case 1:
                #expect(items.count == 1)
                return try .events([Self.completed([reasoning, call])])
            case 2, 3:
                #expect(items.count == (i == 2 ? 4 : 6))
                #expect(items[1] == reasoning && items[2] == call)
                #expect(items[3] == ["type": .string("function_call_output"), "call_id": .string("call_1"),
                                     "output": .string("echo: request")])
                return try .events(["{\"type\":\"response.output_text.delta\",\"delta\":\"Verified\"}",
                                    Self.completed([["type": .string("message"), "role": .string("assistant"),
                                                     "content": [["type": .string("output_text"), "text": .string("Verified")]]]])])
            default: throw FixtureError.unexpectedRequest
            }
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session, fast: fast)
        let config = AgentConfig(model: "fixture-model", systemPrompt: "Use the local tools")
        let echo = EchoTool()
        do {
            let (events, first) = await collect(AgentLoop.run(messages: [.user("do the work")], provider: provider, tools: [echo], config: config))
            let result = try #require(first)
            #expect(result.failure == nil && result.text == "Verified" && result.stats.inputTokens == 38)
            #expect(events.contains { if case .textDelta("Verified") = $0 { true } else { false } })
            let store = try SessionStore(url: url, id: "responses", workingDirectory: directory)
            try store.append([.user("do the work")] + result.newMessages)
        }
        let saved = try SessionStore.read(at: url).context
        let (_, continuation) = await collect(AgentLoop.run(messages: saved + [.user("continue")], provider: provider, tools: [echo], config: config))
        #expect(continuation?.text == "Verified" && continuation?.failure == nil)
        #expect(echo.counter.count == 1 && counter.read() == 3)
    }

    @Test func mixedScriptHistorySurvivesReopen() async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = try SessionStore.path(in: directory, id: "scripts")
        let script = "text(`π\n\"quoted\"`)"
        let custom: JSONValue = ["type": .string("custom_tool_call"), "call_id": .string("native"),
                                 "name": .string("codemode"), "input": .string(script), "status": .string("completed")]
        let old: JSONValue = ["type": .string("function_call"), "call_id": .string("old"),
                              "name": .string("codemode"), "arguments": .string("{}")]
        var reader = ResponsesStream(scriptNames: [])
        let events = try reader.consume("data: " + Self.completed([old]))
        guard case .done(let legacy, _) = events.first else { throw FixtureError.unexpectedRequest }
        let prior: [Message] = [.user("old"), .assistant(legacy),
                                .tool(.init(callID: "old", name: "codemode", content: "prior", isError: false)), .user("run")]
        let counter = Locked(0)
        let session = fixtureSession { request in
            let body = try JSONValue.parse(requestBody(request))
            guard case .array(let all) = body["input"], case .array(let namespaces) = body["tools"],
                  case .array(let tools) = namespaces.first?["tools"] else { throw FixtureError.unexpectedRequest }
            #expect(all.first?["role"] == .string("developer"))
            let items = Array(all.dropFirst())
            #expect(tools.first?["format"]?["type"] == .string("text"))
            #expect(tools.first?["type"] == .string("custom"))
            #expect(tools.last?["type"] == .string("function"))
            #expect(items[2]["type"] == .string("function_call_output"))
            if counter.mutate({ $0 += 1; return $0 }) == 1 { return try .events([Self.completed([custom])]) }
            #expect(items[4] == custom)
            #expect(items[5]["type"] == .string("custom_tool_call_output"))
            #expect(items[5]["call_id"] == .string("native"))
            #expect(items[5]["output"] == .string("echo: " + script))
            return try .events([Self.completed([["type": .string("message"), "role": .string("assistant"),
                "content": [["type": .string("output_text"), "text": .string("OK")]]]])])
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session)
        let config = AgentConfig(model: "fixture-model")
        #expect(CodemodeTool(workspaceTools: []).definition.acceptsRawScript)
        let tools: [any Tool] = [ScriptEcho(), ShellTool(workspace: Workspace(root: directory))]
        let (_, first) = await collect(AgentLoop.run(messages: prior, provider: provider, tools: tools, config: config))
        let result = try #require(first)
        #expect(result.failure == nil)
        try SessionStore(url: url, id: "scripts", workingDirectory: directory).append(prior + result.newMessages)
        let saved = try SessionStore.read(at: url).context
        let (_, next) = await collect(AgentLoop.run(messages: saved + [.user("again")], provider: provider, tools: tools, config: config))
        #expect(next?.text == "OK" && counter.read() == 3)
    }

    private struct ScriptEcho: ScriptInputTool {
        let name = "codemode", description = "script echo"
        let parameters: JSONValue = .object([:])
        func call(arguments: JSONValue) async throws -> ToolOutput {
            .text("echo: " + (arguments["script"]?.stringValue ?? "missing"))
        }
    }

    @Test func responsesDeltasPreserveWireTextAndIgnoreToolFragments() throws {
        var reader = ResponsesStream(scriptNames: [])
        for padding in ["", String(repeating: "x", count: 5_000)] {
            // Exercise both the token-sized path and the full decoder. Nested fields
            // must never be mistaken for the event type or visible delta.
            let line = #"data: {"metadata":{"type":"error","delta":"hidden"},"padding":"\#(padding)","delta":" \n\"café\" \ud83d\ude00 ","type":"response.output_text.delta"}"#
            let events = try reader.consume(line)
            guard case .textDelta(let text) = events.first else { throw FixtureError.unexpectedRequest }
            #expect(events.count == 1 && text == " \n\"café\" 😀 ")
        }
        for line in [#"data:{"type":"response.refusal.delta","delta":"no"}"#,
                     #"data:{"type":"response.refusal\u002edelta","delta":"no"}"#,
                     #"data:\#u{2003}{"type":"response.refusal.delta","delta":"no"}"#] {
            let refusal = try reader.consume(line)
            guard case .textDelta("no") = refusal.first else { throw FixtureError.unexpectedRequest }
        }
        for line in ["event: response.completed", "data:  [DONE]  ",
                     #"data: {"type":"response.output_text.delta","delta":42}"#,
                     #"data: {"type":"response.function_call_arguments.delta","delta":"{}"}"#,
                     #"data: {"type":"response.custom_tool_call_input.delta","delta":"script"}"#] {
            let events = try reader.consume(line)
            #expect(events.isEmpty && !reader.completed)
        }
        let final = try reader.consume("data: " + Self.completed([]))
        guard case .done(_, let usage) = final.first else { throw FixtureError.unexpectedRequest }
        #expect(reader.completed && usage?.inputTokens == 19 && usage?.outputTokens == 8 && usage?.cacheHitTokens == 5)
        let trailing = try reader.consume(#"data:{"type":"response.output_text.delta","delta":"late"}"#)
        #expect(trailing.isEmpty)
    }

    @Test func responsesErrorPayloadsCannotMasqueradeAsDeltas() throws {
        for line in [#"data:{"type":"error","message":"response.output_text.delta","code":"context_length_exceeded"}"#,
                     #"data:{"type":"error","error":{"type":"response.output_text.delta","code":"context_length_exceeded"}}"#] {
            var reader = ResponsesStream(scriptNames: [])
            do {
                _ = try reader.consume(line)
                Issue.record("Expected a context overflow")
            } catch ProviderError.contextOverflow { }
        }
    }

    @Test func responsesRejectMalformedFramesBeforeYieldingText() {
        for line in [#"data: {"type":"response.output_text.delta","delta":"oops""#,
                     #"data: {"type":"response.output_text.delta","delta":"oops","unused":"\q"}"#,
                     #"data: {"type":"response.custom_tool_call_input.delta","unused":01}"#,
                     #"data: {"delta":"oops"}"#, #"data: {"type":42}"#] {
            var reader = ResponsesStream(scriptNames: [])
            #expect(throws: ProviderError.self) { try reader.consume(line) }
        }
    }

    @Test func invalidCustomCallsFailBeforeDispatch() throws {
        for payload in [#""name":"shell","input":"x""#, #""name":"codemode","input":null"#,
                        #""name":"codemode","input":"x","status":"incomplete""#,
                        #""name":"codemode","input":"x","namespace":"other""#] {
            var reader = ResponsesStream(scriptNames: ["codemode"])
            let item = try JSONValue.parse("{\"type\":\"custom_tool_call\",\"call_id\":\"c\",\(payload)}")
            let line = try Self.completed([item])
            #expect(throws: ProviderError.self) { try reader.consume("data: " + line) }
        }
    }

    @Test func invalidRequestErrorsKeepOnlyKnownFieldsAndSafeRequestIDs() {
        for field in ["reasoning.effort", "service_tier", "tools", "input"] {
            let error: JSONValue = ["type": .string("invalid_request_error"), "code": .string("invalid_value"),
                                    "param": .string(field), "message": .string("provider-secret-content")]
            #expect(OpenAIResponsesProvider.responseError(error, status: 400, requestID: "req_fixture_123")
                    == .http(status: 400, body: "invalid_value in \(field) (request req_fixture_123)"))
        }

        let unknown: JSONValue = ["type": .string("invalid_request_error"), "code": .string("invalid_value"),
                                  "param": .string("tools[0].private_key=sk_fixture_secret"),
                                  "message": .string("provider-secret-content")]
        let result = OpenAIResponsesProvider.responseError(unknown, status: 400, requestID: "req_fixture_123")
        #expect(result == .http(status: 400, body: "invalid_value (request req_fixture_123)"))
        #expect(!String(describing: result).contains("secret"))
    }

    @Test func httpInvalidRequestKeepsStatusFieldAndHeaderRequestID() async {
        let session = fixtureSession { request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            var reply = Reply(status: 400, body: Data(#"{"error":{"type":"invalid_request_error","code":"invalid_value","param":"reasoning.effort","message":"provider-secret-content"}}"#.utf8))
            reply.requestID = "req_http_123"
            return reply
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session)
        do {
            for try await _ in provider.stream(.init(model: "gpt-6.3-astra", messages: [.user("fixture")])) { }
            Issue.record("Expected an invalid request")
        } catch let error as ProviderError {
            #expect(error == .http(status: 400, body: "invalid_value in reasoning.effort (request req_http_123)"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test func websocketInvalidRequestKeepsSafeFieldAndRequestID() throws {
        var reader = ResponsesStream(scriptNames: [])
        let event = #"data:{"type":"response.failed","request_id":"req_ws_123","response":{"error":{"type":"invalid_request_error","code":"invalid_value","param":"service_tier","message":"provider-secret-content"}}}"#
        #expect(throws: ProviderError.stream("invalid_value in service_tier (request req_ws_123)")) {
            try reader.consume(event)
        }
    }

    @Test func incompleteToolStreamCannotExecute() async {
        let session = fixtureSession { _ in
            .events([#"{"type":"response.output_item.done","item":{"type":"function_call","call_id":"call_1","name":"echo","arguments":"{}"}}"#,
                         #"{"type":"response.incomplete","response":{"status":"incomplete"}}"#])
        }
        defer { session.invalidateAndCancel() }
        let echo = EchoTool()
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session)
        let (_, result) = await collect(AgentLoop.run(messages: [.user("a tool request")], provider: provider,
                                                     tools: [echo], config: AgentConfig(model: "fixture-model")))
        #expect(result?.failure != nil && echo.counter.count == 0)
        #expect(result?.stats.turnsWithUsage == 0)
    }

    @Test(arguments: [false, true])
    func doesNotRetryAChatGPTPlanLimit(afterHeaders: Bool) async throws {
        let requests = Locked(0)
        let session = fixtureSession { _ in
            requests.mutate { $0 += 1 }
            if afterHeaders {
                return .events([#"{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}}"#])
            }
            return .init(status: 429, body: Data(#"{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}"#.utf8))
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session)
        let (_, outcome) = await collect(AgentLoop.run(messages: [.user("fixture")], provider: provider,
                                                      config: AgentConfig(model: "fixture-model")))
        let failure = try #require(outcome?.failure)
        #expect(failure.message.contains("ChatGPT plan usage limit"))
        #expect(requests.read() == 1 && outcome?.stats.retries == 0)
    }

    @Test func rateLimitUsesRemainingDelayAndHTTPDate() async throws {
        #expect(OpenAIProvider.rateLimitDelay("2", elapsedSinceHeaders: .milliseconds(750)) == 1.25)
        #expect(OpenAIProvider.rateLimitDelay("0.5", elapsedSinceHeaders: .seconds(1)) == 0)
        let session = fixtureSession { _ in
            Reply(status: 429, retryAfter: "Sun, 06 Nov 1994 08:49:37 GMT", body: Data())
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture-access" }, session: session)
        do {
            for try await _ in provider.stream(.init(model: "fixture", messages: [.user("test")])) {}
            Issue.record("Expected a rate limit")
        } catch ProviderError.rateLimited(status: 429, body: _, retryAfter: let delay) {
            #expect(delay == 0)
        }
    }

    @Test func claudeCatalogUsesOnlyAPIKeyAndRejectsBrokenPagination() async throws {
        let route = try ProviderRoute(name: "anthropic", base: nil, key: "fixture", environment: [:])
        for status in [200, 401, 403] {
            let session = fixtureSession { request in
                #expect(request.url?.host == "api.anthropic.com")
                #expect(request.url?.path == "/v1/models")
                #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture")
                #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                let second = request.url?.query?.contains("after_id=first") == true
                let body = second ? #"{"data":[{"id":"first"},{"id":"second"}],"has_more":false}"#
                                  : #"{"data":[{"id":"first"}],"has_more":true,"last_id":"first"}"#
                return Reply(status: status, body: Data(body.utf8))
            }
            defer { session.invalidateAndCancel() }
            if status == 200 {
                let ids = try await route.availableIDs(session: session)
                #expect(ids == ["first", "second"])
            } else {
                await #expect(throws: ProviderRoute.Invalid.self) { try await route.availableIDs(session: session) }
            }
        }
        let stuck = fixtureSession { _ in
            Reply(body: Data(#"{"data":[],"has_more":true,"last_id":"repeat"}"#.utf8))
        }
        defer { stuck.invalidateAndCancel() }
        await #expect(throws: ProviderRoute.Invalid.self) { try await route.availableIDs(session: stuck) }
    }

    @Test func googleRefreshOnlyOnRejectedToken() async throws {
        let route = try ProviderRoute(name: "gemini", base: nil, key: nil, environment: ["GOOGLE_CLOUD_PROJECT": "test-cloud"])
        for status in [401, 403] {
            let sent = Locked<[String]>([])
            let session = fixtureSession { request in
                #expect(request.url == route.endpoint.appendingPathComponent("chat/completions"))
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                sent.mutate { $0.append(auth) }
                if auth == "Bearer old" { return Reply(status: status, body: Data()) }
                return .events([#"{"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#, "[DONE]"])
            }
            defer { session.invalidateAndCancel() }
            var provider = OpenAIProvider(baseURL: route.endpoint, apiKey: "", session: session)
            provider.googleToken = { rejected in rejected == nil ? "old" : "new" }
            var output = ""
            do {
                for try await event in provider.stream(.init(model: "google/gemini-test", messages: [.user("test")])) {
                    if case .textDelta(let delta) = event { output += delta }
                }
                #expect(status == 401 && output == "ok")
            } catch ProviderError.unauthorized(let code, _) {
                #expect(status == 403 && code == 403)
            }
            #expect(sent.read() == (status == 401 ? ["Bearer old", "Bearer new"] : ["Bearer old"]))
        }
    }

    private final class Socket: ResponsesSocket {
        let sent = Locked<[String]>([])
        let closed = Locked(false)
        let frames: Locked<[String]>
        var failSend: Bool { frames.read().first == "fail-send" }
        init(_ frames: [String]) { self.frames = Locked(frames) }
        func send(_ text: String) async throws {
            sent.mutate { $0.append(text) }
            if failSend { throw ChatGPTError("fixture-secret") }
        }
        func receive() async throws -> String {
            guard let frame = frames.mutate({ $0.isEmpty ? nil : $0.removeFirst() }) else {
                throw ChatGPTError("fixture-secret")
            }
            if frame == "block" { try await Task.sleep(for: .seconds(30)) }
            return frame
        }
        func close() { closed.mutate { $0 = true } }
    }

    @Test func webSocketSerializesAndReusesOnlyWithinOneCredential() async throws {
        let session = fixtureSession { _ in Issue.record("unexpected HTTP request"); throw FixtureError.unexpectedRequest }
        defer { session.invalidateAndCancel() }
        let delta = #"{"type":"response.output_text.delta","delta":"hello"}"#
        let completed = try Self.completed([])
        let first = Socket([delta, completed, delta, completed])
        let second = Socket([delta, completed])
        let token = Locked("one")
        let opened = Locked(0)
        let webSocket = ResponsesWebSocket { request in
            #expect(request.url?.absoluteString == "wss://api.openai.com/v1/responses")
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token.read())")
            #expect(request.value(forHTTPHeaderField: "session-id") == "fixture-id")
            return opened.mutate { $0 += 1; return $0 == 1 ? first : second }
        }
        let provider = OpenAIResponsesProvider(accessToken: { token.read() }, session: session, speed: .init(fast: true),
                                               conversation: "fixture-id", webSocket: webSocket)
        let request = ChatRequest(model: "example", messages: [.user("a"), .user("b")])
        @Sendable func turn() async throws {
            var events = 0
            for try await event in provider.stream(request) {
                switch event {
                case .textDelta("hello"): #expect(events == 0)
                case .done(_, let usage): #expect(events == 1 && usage?.inputTokens == 19)
                default: Issue.record("unexpected event")
                }
                events += 1
            }
            #expect(events == 2)
        }
        async let a: Void = turn()
        async let b: Void = turn()
        _ = try await (a, b)
        #expect(!first.closed.read() && opened.read() == 1 && first.sent.read().count == 2)
        token.mutate { $0 = "two" }
        try await turn()
        #expect(first.closed.read() && opened.read() == 2 && second.sent.read().count == 1)
        let sent = try #require(first.sent.read().first)
        let frame = try JSONValue.parse(Data(sent.utf8))
        #expect(frame["type"] == .string("response.create") && frame["store"] == .bool(false))
        #expect(frame["stream"] == nil && frame["previous_response_id"] == nil)
        #expect(frame["service_tier"] == .string("priority"))
        #expect(try frame["input"] == JSONValue.parse(provider.requestBody(request))["input"])
    }

    @Test func webSocketUpgradeRejectionUsesUnchangedHTTPAndCoolsDown() async throws {
        let opened = Locked(0), posts = Locked(0)
        let session = fixtureSession { request in
            let body = try JSONValue.parse(requestBody(request))
            #expect(request.httpMethod == "POST" && body["stream"] == .bool(true) && body["type"] == nil)
            posts.mutate { $0 += 1 }
            return try .events([Self.completed([])])
        }
        defer { session.invalidateAndCancel() }
        let provider = OpenAIResponsesProvider(accessToken: { "fixture" }, session: session, speed: .init(fast: false),
                                               webSocket: ResponsesWebSocket { _ in
            opened.mutate { $0 += 1 }
            throw URLError(.badServerResponse)
        })
        for _ in 0..<2 {
            for try await _ in provider.stream(.init(model: "fixture", messages: [.user("hi")])) {}
        }
        #expect(opened.read() == 1 && posts.read() == 2)
    }

    @Test(arguments: [["fail-send"], [], ["malformed"], [#"{"type":"response.incomplete"}"#],
                      [#"{"type":"error","error":{"message":"fixture-secret"}}"#]])
    func webSocketNeverReplaysAfterSend(frames: [String]) async throws {
        let session = fixtureSession { _ in Issue.record("duplicate request"); throw FixtureError.unexpectedRequest }
        defer { session.invalidateAndCancel() }
        let socket = Socket(frames)
        let provider = OpenAIResponsesProvider(accessToken: { "fixture" }, session: session, speed: .init(fast: false),
                                               webSocket: ResponsesWebSocket { _ in socket })
        let (_, result) = await collect(AgentLoop.run(messages: [.user("hi")], provider: provider, tools: [],
                                                      config: .init(model: "fixture", retryDelay: .zero)))
        let failure = try #require(result?.failure)
        #expect(!String(describing: failure).contains("fixture-secret"))
        #expect(socket.sent.read().count == 1 && socket.closed.read() && result?.stats.retries == 0)
    }

    @Test func webSocketCancellationClosesAndDiscardsConnection() async throws {
        let session = fixtureSession { _ in Issue.record("unexpected fallback"); throw FixtureError.unexpectedRequest }
        defer { session.invalidateAndCancel() }
        let first = Socket([#"{"type":"response.output_text.delta","delta":"hi"}"#, "block"])
        let second = try Socket([Self.completed([])])
        let opened = Locked(0)
        let provider = OpenAIResponsesProvider(accessToken: { "fixture" }, session: session, speed: .init(fast: false),
                                               webSocket: ResponsesWebSocket { _ in
            opened.mutate { $0 += 1; return $0 == 1 ? first : second }
        })
        let request = ChatRequest(model: "fixture", messages: [.user("hi")])
        let consumer = Task {
            for try await _ in provider.stream(request) { withUnsafeCurrentTask { $0?.cancel() } }
        }
        _ = await consumer.result
        for try await _ in provider.stream(request) {}
        #expect(first.closed.read() && opened.read() == 2 && second.sent.read().count == 1)
    }

    private static func completed(_ output: [JSONValue]) throws -> String {
        let frame: JSONValue = ["type": .string("response.completed"), "response": ["status": .string("completed"),
            "output": .array(output), "usage": ["input_tokens": .number(19), "output_tokens": .number(8),
                                                  "input_tokens_details": ["cached_tokens": .number(5)]]]]
        return String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
    }
}

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("chatgpt-fixture-\(UUID().uuidString)")
}

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let mutex = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { mutex.withLock { value } }
    @discardableResult func mutate<T>(_ update: (inout Value) -> T) -> T { mutex.withLock { update(&value) } }
}

private enum FixtureError: Error { case unexpectedRequest }
private struct Reply {
    var status = 200
    var type = "application/json"
    var retryAfter: String?
    var requestID: String?
    let body: Data
    static func json(_ value: Any) throws -> Reply { .init(body: try JSONSerialization.data(withJSONObject: value)) }
    static func events(_ values: [String]) -> Reply {
        .init(type: "text/event-stream", body: Data(values.map { "data: \($0)\r\n\r\n" }.joined().utf8))
    }
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    static let response = Locked<(@Sendable (URLRequest) throws -> Reply)?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.response.read(), let url = request.url else { throw FixtureError.unexpectedRequest }
            let reply = try handler(request)
            var headers = ["Content-Type": reply.type]
            headers["Retry-After"] = reply.retryAfter
            headers["x-request-id"] = reply.requestID
            let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func fixtureSession(_ handler: @escaping @Sendable (URLRequest) throws -> Reply) -> URLSession {
    FixtureProtocol.response.mutate { $0 = handler }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FixtureProtocol.self]
    return URLSession(configuration: config)
}

private func requestBody(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try #require(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 2048)
    while true {
        let n = stream.read(&buffer, maxLength: buffer.count)
        if n < 0 { throw FixtureError.unexpectedRequest }
        if n == 0 { return result }
        result.append(contentsOf: buffer.prefix(n))
    }
}

private func query(_ url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } })
}

private func formData(_ request: URLRequest) throws -> [String: String] {
    let body = String(decoding: try requestBody(request), as: UTF8.self)
    return query(try #require(URL(string: "https://fixture.test/?" + body)))
}

private struct IdentityFixture: @unchecked Sendable {
    let privateKey: SecKey
    let jwks: Data

    init() throws {
        privateKey = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                       kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let der = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        // Security exports a 2048-bit RSA key as a padded 256-byte modulus and 65537.
        #expect(der.count == 270)
        let key = ["kid": "fixture-key", "alg": "RS256", "use": "sig", "kty": "RSA",
                   "n": ChatGPTIdentity.base64URL(der.subdata(in: 9..<265)), "e": "AQAB"]
        jwks = try JSONSerialization.data(withJSONObject: ["keys": [key]])
    }

    func token(nonce: String) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["kid": "fixture-key", "alg": "RS256"])
        let claims = try JSONSerialization.data(withJSONObject: ["iss": "https://auth.openai.com", "aud": "oaiapp_fixture",
            "exp": Int(Date().timeIntervalSince1970) + 1800, "nonce": nonce, "sub": "fixture-subject", "email": "person@example.test"])
        let input = ChatGPTIdentity.base64URL(header) + "." + ChatGPTIdentity.base64URL(claims)
        let sig = try #require(SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil))
        return input + "." + ChatGPTIdentity.base64URL(sig as Data)
    }
}
#endif
