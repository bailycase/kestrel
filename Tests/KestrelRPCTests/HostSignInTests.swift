import AgentCore
import AgentTools
import Foundation
import Testing
@testable import KestrelRPC

/// A remote MCP server the host signs in to (`"auth":"host"`): Kestrel asks the host for each request's `Authorization`,
/// renews it as pi renews a token, and says to sign in when only that helps. The host is played by the test.
@Suite("Host sign-ins for MCP servers")
struct HostSignInTests {
    // MARK: - The wire

    @Test func aQuestionNamesTheServerAndTheAnswerReadsBack() async throws {
        let wire = Wire()
        let signIns = HostSignIns(timeout: 5) { wire.add($0) }
        let asked = Task { await signIns.ask(server: "acme", reason: "unauthorized", rejected: "c1", challenge: "Bearer error=\"invalid_token\"") }
        let request = try await eventually { wire.all.first }
        #expect(request["type"] as? String == "mcp_credential_request")
        #expect(request["server"] as? String == "acme" && request["reason"] as? String == "unauthorized")
        #expect(request["rejected"] as? String == "c1" && (request["challenge"] as? String)?.contains("invalid_token") == true)
        signIns.respond(id: try #require(request["id"] as? String),
                        ["authorization": "Bearer at-2", "credential": "c2", "expiresAt": 1_900_000_000_000.0])
        #expect(await asked.value == .authorization("Bearer at-2", credential: "c2", expiresAt: Date(timeIntervalSince1970: 1_900_000_000)))

        #expect(HostSignIns.answer([:]) == HostSignIns.Answer.none)
        #expect(HostSignIns.answer(["error": "needs_sign_in", "message": "MCP server \"acme\" requires sign-in."]) == .needsSignIn("MCP server \"acme\" requires sign-in."))
        #expect(HostSignIns.answer(["error": "failed", "message": "no engine"]) == .failed("no engine"))
    }

    @Test func noAnswerInTimeFailsAndAGoneHostAnswersEveryQuestion() async throws {
        let wire = Wire()
        let quick = HostSignIns(timeout: 0.2) { wire.add($0) }
        guard case .failed(let reason) = await quick.ask(server: "acme", reason: "start", rejected: nil, challenge: nil) else {
            Issue.record("an unanswered question should fail"); return
        }
        #expect(reason.contains("did not answer"))

        let signIns = HostSignIns(timeout: 60) { wire.add($0) }
        let waiting = Task { await signIns.ask(server: "acme", reason: "start", rejected: nil, challenge: nil) }
        _ = try await eventually { wire.all.count == 2 ? true : nil }
        signIns.failAll()
        #expect(await waiting.value == .failed("the host is gone"))
        #expect(await signIns.ask(server: "acme", reason: "start", rejected: nil, challenge: nil) == .failed("the host is gone"))
    }

    // MARK: - Requests

    @Test func eachRequestCarriesTheHostsValueAndAnExpiredOneIsRenewedOnce() async throws {
        let server = FakeServer(valid: ["at-1"])
        let host = FakeHost { reason, _ in
            switch reason {
            case "start": return .authorization("Bearer at-1", credential: "c1", expiresAt: nil)
            default: server.accept("at-2"); return .authorization("Bearer at-2", credential: "c2", expiresAt: nil)
            }
        }
        let client = server.client(signIn: HostSignIn(server: "acme", ask: host.ask))
        _ = try await client.initialize()
        #expect(try await client.call(name: "list_issues", arguments: .object([:])).text == "ISSUE-1")
        // The token expires mid-session: the server refuses it, the host renews it, and the call goes again.
        server.revoke("at-1")
        #expect(try await client.call(name: "list_issues", arguments: .object([:])).text == "ISSUE-1")
        #expect(host.questions == [Question(reason: "start", rejected: nil), Question(reason: "unauthorized", rejected: "c1")])
        #expect(server.authorizations.suffix(2) == ["Bearer at-1", "Bearer at-2"], "refused once, sent again with the new value")
        #expect(server.challenges.last?.contains("resource_metadata") == true)
    }

    @Test func aValueAboutToExpireIsRenewedBeforeItIsSent() async throws {
        let server = FakeServer(valid: ["at-1", "at-2"])
        let host = FakeHost { reason, _ in
            reason == "start" ? .authorization("Bearer at-1", credential: "c1", expiresAt: Date().addingTimeInterval(5))
                : .authorization("Bearer at-2", credential: "c2", expiresAt: Date().addingTimeInterval(3600))
        }
        let client = server.client(signIn: HostSignIn(server: "acme", ask: host.ask))
        _ = try await client.initialize()
        #expect(host.questions.map(\.reason) == ["start", "expiring"], "the first value was within 30 seconds of its end")
        #expect(server.authorizations == ["Bearer at-1", "Bearer at-2"])
        _ = try await client.listTools()
        #expect(host.questions.count == 2, "a fresh value is not asked for again")
    }

    @Test func whenOnlyASignInHelpsTheModelIsToldAndASignInMadeSinceIsPickedUp() async throws {
        let server = FakeServer(valid: ["at-1"])
        let signedIn = Flag()
        let host = FakeHost { reason, rejected in
            switch reason {
            case "start": return .authorization("Bearer at-1", credential: "c1", expiresAt: nil)
            case "unauthorized": return .needsSignIn("MCP server \"acme\" requires sign-in. Run /mcp to sign in.")
            default:
                guard signedIn.value else { return .needsSignIn(nil) }
                server.accept("at-9")
                return .authorization("Bearer at-9", credential: "c9", expiresAt: nil)
            }
        }
        let signIn = HostSignIn(server: "acme", ask: host.ask)
        let client = server.client(signIn: signIn)
        _ = try await client.initialize()
        server.revoke("at-1")
        let tool = MCPToolAdapter(client: client, tool: MCPTool(name: "list_issues", description: "", inputSchema: .object([:])), name: "mcp__acme__list_issues")
        let refused = try await tool.call(arguments: .object([:]))
        #expect(refused.isError && refused.content == "MCP server \"acme\" requires sign-in. Run /mcp to sign in.")
        #expect(signIn.needsSignIn)
        // Still not signed in: the host is asked whether a sign-in was made since the refused one, and says no.
        #expect(try await tool.call(arguments: .object([:])).isError)
        #expect(host.questions.last == Question(reason: "check", rejected: "c1"))

        signedIn.set()
        let answered = try await tool.call(arguments: .object([:]))
        #expect(!answered.isError && answered.content == "ISSUE-1")
        #expect(!signIn.needsSignIn)
    }

    @Test func aStepUpChallengeIsReportedAndRequestsAtOnceShareOneQuestion() async throws {
        let server = FakeServer(valid: ["at-1"])
        let host = FakeHost { reason, _ in
            if reason == "start" { return .authorization("Bearer at-1", credential: "c1", expiresAt: nil) }
            try? await Task.sleep(for: .milliseconds(100))
            server.accept("at-2")
            return .authorization("Bearer at-2", credential: "c2", expiresAt: nil)
        }
        let client = server.client(signIn: HostSignIn(server: "acme", ask: host.ask))
        _ = try await client.initialize()
        server.revoke("at-1")
        async let first = client.call(name: "list_issues", arguments: .object([:]))
        async let second = client.call(name: "list_issues", arguments: .object([:]))
        #expect(try await [first.text, second.text] == ["ISSUE-1", "ISSUE-1"])
        #expect(host.questions.filter { $0.reason == "unauthorized" }.count == 1, "\(host.questions)")

        server.stepUp = true
        _ = try? await client.call(name: "list_issues", arguments: .object([:]))
        #expect(host.questions.filter { $0.reason == "unauthorized" }.count == 2, "a 403 asking for more scope is a refusal")
    }

    // MARK: - Servers

    @Test func aServerConnectsOnceTheHostAnswersAndOneThatNeededASignInJoinsTheNextRun() async throws {
        let server = FakeServer(valid: [])
        let wire = Wire()
        let signIns = HostSignIns(timeout: 5) { wire.add($0) }
        let spec = try MCPServerSpec.parse(#"{"name":"acme","url":"https://acme.test/mcp","auth":"host"}"#, cwd: URL(fileURLWithPath: "/"), environment: [:])
        #expect(spec.hostSignIn)
        _ = signIns.add(spec, label: "acme", url: server.url, headers: [:], timeout: 5, session: server.session)
        let thread = AgentThread(sessionID: "s", model: "m", provider: NoProvider(), tools: [])
        let notices = Wire()
        signIns.start(thread: thread) { notices.add(["message": $0]) }
        // The host has no sign-in for it yet.
        let first = try await eventually { wire.all.first { $0["reason"] as? String == "start" } }
        signIns.respond(id: try #require(first["id"] as? String), [:])
        let unauthorized = try await eventually { wire.all.first { $0["reason"] as? String == "unauthorized" } }
        signIns.respond(id: try #require(unauthorized["id"] as? String), ["error": "needs_sign_in"])
        let notice = try await eventually { notices.all.first?["message"] as? String }
        #expect(notice == "MCP servers need attention:\n  acme: needs sign-in")
        #expect(thread.currentTools().isEmpty)

        // Signed in since: the next run's pass asks, connects it and offers its tools.
        server.accept("at-5")
        let before = Task { await signIns.beforeRun(thread: thread) }
        let check = try await eventually { wire.all.first { $0["reason"] as? String == "check" } }
        #expect(check["rejected"] == nil, "nothing was sent before")
        signIns.respond(id: try #require(check["id"] as? String), ["authorization": "Bearer at-5", "credential": "c5"])
        await before.value
        #expect(thread.currentTools().map(\.name) == ["mcp__acme__list_issues"])
    }
}

// MARK: - Fixtures

private struct Question: Equatable, CustomStringConvertible {
    var reason: String
    var rejected: String?
    var description: String { "\(reason)(\(rejected ?? "-"))" }
}

/// Plays the host: answers each question with `answer`, and keeps what it was asked.
private final class FakeHost: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [Question] = []
    private let answer: @Sendable (String, String?) async -> HostSignIns.Answer
    init(_ answer: @escaping @Sendable (String, String?) async -> HostSignIns.Answer) { self.answer = answer }
    var questions: [Question] { lock.withLock { asked } }
    var ask: HostSignIn.Ask {
        { [self] reason, rejected, _ in
            lock.withLock { asked.append(Question(reason: reason, rejected: rejected)) }
            return await answer(reason, rejected)
        }
    }
}

private final class Wire: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [[String: Any]] = []
    var all: [[String: Any]] { lock.withLock { records } }
    func add(_ record: [String: Any]) { lock.withLock { records.append(record) } }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

private struct NoProvider: ChatProvider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> { AsyncThrowingStream { $0.finish() } }
}

private func eventually<T>(_ produce: () -> T?) async throws -> T {
    for _ in 0..<400 {
        if let value = produce() { return value }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw URLError(.timedOut)
}

/// An OAuth-protected MCP server behind a URL protocol: a request without a valid bearer is refused with a challenge.
private final class FakeServer: @unchecked Sendable {
    let host = "mcp-\(UUID().uuidString.lowercased()).test"
    var url: URL { URL(string: "https://\(host)/mcp")! }
    private let lock = NSLock()
    private var valid: Set<String>
    private var sent: [String] = []
    private var refusals: [String] = []
    private var stepping = false

    init(valid: Set<String>) {
        self.valid = valid
        FakeServerProtocol.servers.withLock { $0[host] = self }
    }

    var authorizations: [String] { lock.withLock { sent } }
    var challenges: [String] { lock.withLock { refusals } }
    var stepUp: Bool {
        get { lock.withLock { stepping } }
        set { lock.withLock { stepping = newValue } }
    }
    func accept(_ token: String) { lock.withLock { _ = valid.insert(token) } }
    func revoke(_ token: String) { lock.withLock { _ = valid.remove(token) } }

    var session: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServerProtocol.self]
        return URLSession(configuration: config)
    }

    func client(signIn: HostSignIn) -> MCPHTTPClient {
        MCPHTTPClient(url: url, timeout: 5, session: session, authorization: signIn)
    }

    func answer(_ request: URLRequest, body: Data) -> (Int, [String: String], Data) {
        let authorization = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let token = authorization.hasPrefix("Bearer ") ? String(authorization.dropFirst(7)) : ""
        let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let (allowed, stepUp): (Bool, Bool) = lock.withLock {
            sent.append(authorization)
            return (valid.contains(token), stepping)
        }
        if !allowed || stepUp {
            let challenge = stepUp ? #"Bearer error="insufficient_scope", scope="issues:write""#
                : #"Bearer resource_metadata="https://\#(host)/.well-known/oauth-protected-resource/mcp""#
            lock.withLock { refusals.append(challenge) }
            return (stepUp ? 403 : 401, ["WWW-Authenticate": challenge, "Content-Type": "application/json"], Data(#"{"error":"unauthorized"}"#.utf8))
        }
        guard let id = message["id"] else { return (202, [:], Data()) }
        let result: Any
        switch message["method"] as? String {
        case "initialize": result = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]], "serverInfo": ["name": "acme", "version": "1"]]
        case "tools/list": result = ["tools": [["name": "list_issues", "description": "Lists issues.", "inputSchema": ["type": "object"]]]]
        default: result = ["content": [["type": "text", "text": "ISSUE-1"]]]
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])) ?? Data()
        return (200, ["Content-Type": "application/json"], data)
    }
}

private final class FakeServerProtocol: URLProtocol, @unchecked Sendable {
    static let servers = Mutex<[String: FakeServer]>([:])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let host = request.url?.host, let server = Self.servers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer.prefix(n)) }
        }
        let (status, headers, data) = server.answer(request, body: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A value behind a lock.
private final class Mutex<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}
