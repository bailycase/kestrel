#if os(macOS) || os(Linux)

import AgentCore
import AgentTools
import Dispatch
import Foundation

/// Remote MCP servers the host signs in to (`"auth":"host"`), as pi's MCP signs a thread's servers in: the host holds the
/// sign-in (its credential store, the refresh token, the server's OAuth metadata) and Kestrel asks it for each request's
/// `Authorization`, never keeping a refresh token or writing a credential anywhere:
///
///     {"type":"mcp_credential_request","id","server","reason","rejected"?,"challenge"?}
///     {"type":"mcp_credential_response","id","authorization"?,"credential"?,"expiresAt"?,"error"?,"message"?}
///
/// `reason` is `start` (the server's first request), `expiring` (the value given expires within 30 seconds, by its
/// `expiresAt` in milliseconds), `unauthorized` (the server refused it: `rejected` is the `credential` the host named it
/// by, `challenge` the server's `WWW-Authenticate`) or `check` (a server that needed a sign-in, before a run: was one made
/// since?). An answer with `authorization` is sent until the server refuses it or it nears `expiresAt`; one with neither
/// it nor `error` sends no `Authorization`; `error` is `needs_sign_in` (with the `message` the model reads) or `failed`.
/// No answer within the host's timeout fails the request.
///
/// These servers connect once the host can answer, in the background: a run's first pass waits for them (at most
/// `startupWait`), as pi's first prompt waits for its servers, and each pass connects one whose sign-in was made since it
/// needed one, as pi reconnects it at a turn's start.
final class HostSignIns: @unchecked Sendable {
    enum Answer: Equatable, Sendable {
        case authorization(String, credential: String?, expiresAt: Date?)
        case none
        case needsSignIn(String?)
        case failed(String)
    }

    /// How long a run's first pass waits for servers still connecting.
    static let startupWait: TimeInterval = 10

    private let lock = NSLock()
    private var pending: [String: CheckedContinuation<Answer, Never>] = [:]
    private var counter = 0
    private var ended = false
    private var remotes: [Remote] = []
    private var startup: Task<Void, Never>?
    private var waitedForStartup = false
    private let send: @Sendable ([String: Any]) -> Void
    private let timeout: Double

    init(timeout: Double, send: @escaping @Sendable ([String: Any]) -> Void) {
        self.timeout = timeout.isFinite && timeout > 0 ? min(timeout, 9_000_000_000) : 120
        self.send = send
    }

    var isEmpty: Bool { lock.withLock { remotes.isEmpty } }

    // MARK: - Asking the host

    func ask(server: String, reason: String, rejected: String?, challenge: String?) async -> Answer {
        let id: String = lock.withLock {
            counter += 1
            return "mcp_credential_\(counter)"
        }
        return await withCheckedContinuation { continuation in
            let closed: Bool = lock.withLock {
                if ended { return true }
                pending[id] = continuation
                return false
            }
            if closed { continuation.resume(returning: .failed("the host is gone")); return }
            var record: [String: Any] = ["type": "mcp_credential_request", "id": id, "server": server, "reason": reason]
            if let rejected { record["rejected"] = rejected }
            if let challenge { record["challenge"] = challenge }
            send(record)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolve(id, .failed("the host did not answer for \(server)'s sign-in"))
            }
        }
    }

    /// The host's `mcp_credential_response`.
    func respond(id: String, _ raw: [String: Any]) {
        resolve(id, Self.answer(raw))
    }

    static func answer(_ raw: [String: Any]) -> Answer {
        let message = (raw["message"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(2000)) }
        switch raw["error"] as? String {
        case "needs_sign_in": return .needsSignIn(message)
        case .some(let other): return .failed(message ?? (other.isEmpty ? "the host could not sign it in" : other))
        case nil: break
        }
        guard let value = raw["authorization"] as? String, !value.isEmpty else { return .none }
        let expiresAt = (raw["expiresAt"] as? Double).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0 / 1000) : nil }
        return .authorization(value, credential: raw["credential"] as? String, expiresAt: expiresAt)
    }

    /// The host is gone: every question is answered with that, and none is asked again.
    func failAll() {
        let waiting: [CheckedContinuation<Answer, Never>] = lock.withLock {
            ended = true
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for continuation in waiting { continuation.resume(returning: .failed("the host is gone")) }
    }

    private func resolve(_ id: String, _ answer: Answer) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(returning: answer)
    }

    // MARK: - Servers

    /// One server the host signs in to: its client, its sign-in, and whether its tools are the thread's yet.
    final class Remote: @unchecked Sendable {
        let label: String
        let client: MCPHTTPClient
        let signIn: HostSignIn
        let spec: MCPServerSpec
        private let lock = NSLock()
        private var connecting = false
        private var registered = false

        init(label: String, client: MCPHTTPClient, signIn: HostSignIn, spec: MCPServerSpec) {
            self.label = label
            self.client = client
            self.signIn = signIn
            self.spec = spec
        }

        /// Not connected, because it needed a sign-in.
        var waitsForSignIn: Bool { lock.withLock { !registered && !connecting } && signIn.needsSignIn }

        /// Claims the connection; false while another is under way or once its tools are in.
        func claim() -> Bool {
            lock.withLock {
                guard !registered, !connecting else { return false }
                connecting = true
                return true
            }
        }

        func finish(registered done: Bool) {
            lock.withLock {
                connecting = false
                if done { registered = true }
            }
        }
    }

    /// A server to connect once the host can answer (`start`).
    func add(_ spec: MCPServerSpec, label: String, url: URL, headers: [String: String], timeout: Double,
             session: URLSession = .shared) -> Remote {
        let name = spec.name ?? label
        let signIn = HostSignIn(server: name) { [weak self] reason, rejected, challenge in
            await self?.ask(server: name, reason: reason, rejected: rejected, challenge: challenge) ?? .failed("the host is gone")
        }
        let remote = Remote(label: label, client: MCPHTTPClient(url: url, headers: headers, timeout: timeout, session: session, authorization: signIn),
                            signIn: signIn, spec: spec)
        lock.withLock { remotes.append(remote) }
        return remote
    }

    /// Connects every server in the background, adding each one's tools to `thread` as it connects, then says which need
    /// the person (`report`, as pi's startup notice does).
    func start(thread: AgentThread, report: @escaping @Sendable (String) -> Void) {
        let all = lock.withLock { remotes }
        guard !all.isEmpty else { return }
        let task = Task.detached { [self] in
            await withTaskGroup(of: Void.self) { group in
                for remote in all { group.addTask { await self.connect(remote, thread: thread) } }
            }
            let lines = all.compactMap { remote -> String? in
                remote.waitsForSignIn ? "  \(remote.spec.name ?? remote.label): needs sign-in" : nil
            }
            if !lines.isEmpty { report((["MCP servers need attention:"] + lines).joined(separator: "\n")) }
        }
        lock.withLock { startup = task }
    }

    /// Before each pass of a run: the first waits for the servers still connecting (at most `startupWait`); every pass
    /// connects a server whose sign-in was made since it needed one.
    func beforeRun(thread: AgentThread) async {
        let (startup, first, all): (Task<Void, Never>?, Bool, [Remote]) = lock.withLock {
            defer { waitedForStartup = true }
            return (self.startup, !waitedForStartup, remotes)
        }
        if first, let startup {
            let finished = await withTaskGroup(of: Bool.self) { group in
                group.addTask { await startup.value; return true }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(Self.startupWait * 1_000_000_000))
                    return false
                }
                let first = await group.next() ?? true
                group.cancelAll()
                return first
            }
            if !finished {
                FileHandle.standardError.write(Data("harness-rpc: MCP servers are still connecting; their tools are added once connected\n".utf8))
            }
        }
        let waiting = all.filter(\.waitsForSignIn)
        guard !waiting.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for remote in waiting { group.addTask { await self.connect(remote, thread: thread) } }
        }
    }

    /// Initializes `remote` and adds its tools to the thread's next run, unless it needs a sign-in or fails.
    private func connect(_ remote: Remote, thread: AgentThread) async {
        guard remote.claim() else { return }
        do {
            let info = try await remote.client.initialize()
            let listed = try await remote.client.listTools()
            let prefix = remote.spec.name.map { "mcp__\($0)__" } ?? ""
            let taken = Set(thread.currentTools().map(\.name))
            var adapters: [any Tool] = [], skipped: [String] = []
            for tool in listed where remote.spec.offers(tool.name) {
                let name = prefix + tool.name
                if taken.contains(name) { skipped.append(name); continue }
                adapters.append(MCPToolAdapter(client: remote.client, tool: tool, name: name, refusal: remote.spec.refusal(tool, as: name)))
            }
            thread.addTools(adapters)
            remote.finish(registered: true)
            var report = "harness-rpc: mcp \(info.name) \(info.version): \(adapters.count) tool(s)"
            if !skipped.isEmpty { report += ", skipped duplicates: \(skipped.joined(separator: ", "))" }
            FileHandle.standardError.write(Data((report + "\n").utf8))
        } catch MCPError.signInRequired {
            remote.finish(registered: false)
            FileHandle.standardError.write(Data("harness-rpc: mcp \(remote.label) needs sign-in\n".utf8))
        } catch {
            remote.finish(registered: false)
            // Never the address or a header: either may hold a token.
            FileHandle.standardError.write(Data("harness-rpc: mcp \(remote.label) failed to initialize\n".utf8))
        }
    }

    func closeAll() {
        for remote in lock.withLock({ remotes }) { remote.client.close() }
    }
}

/// One server's sign-in, held for its requests (`MCPAuthorization`): the value the host gave, renewed as pi renews a
/// token (before it expires, and once after the server refuses it), and whether only a new sign-in helps.
final class HostSignIn: MCPAuthorization, @unchecked Sendable {
    typealias Ask = @Sendable (_ reason: String, _ rejected: String?, _ challenge: String?) async -> HostSignIns.Answer

    /// A value this close to its expiry is renewed before it is sent.
    static let skew: TimeInterval = 30

    let server: String
    private let ask: Ask
    private let lock = NSLock()
    private var asked = false
    private var value: String?
    private var credential: String?
    private var expiresAt: Date?
    /// Set while only a new sign-in helps: the credential the server refused (nil: none was sent), and what to say.
    private var needed: (rejected: String?, message: String?)?
    /// Questions under way, by what they ask: requests at the same moment share one.
    private var asking: [String: Task<HostSignIns.Answer, Never>] = [:]

    init(server: String, ask: @escaping Ask) {
        self.server = server
        self.ask = ask
    }

    var needsSignIn: Bool { lock.withLock { needed != nil } }

    func authorization() async throws -> String? {
        let (asked, needed, expiring, credential): (Bool, (rejected: String?, message: String?)?, Bool, String?) = lock.withLock {
            (self.asked, self.needed, value != nil && (expiresAt.map { $0.timeIntervalSinceNow <= Self.skew } ?? false), self.credential)
        }
        if let needed {
            // Signed in since? A value the server didn't refuse yet is one.
            switch await shared("check", rejected: needed.rejected, challenge: nil) {
            case .authorization(let value, let credential, let expiresAt): hold(value, credential, expiresAt)
            case .none: throw signInError(needed.message)
            case .needsSignIn(let message): throw signInError(message ?? needed.message)
            case .failed(let reason): throw MCPError.connectionClosed("\(server): \(reason)")
            }
        } else if !asked {
            switch await shared("start", rejected: nil, challenge: nil) {
            case .authorization(let value, let credential, let expiresAt): hold(value, credential, expiresAt)
            case .none: hold(nil, nil, nil)
            case .needsSignIn(let message):
                lock.withLock { self.asked = true; self.needed = (nil, message) }
                throw signInError(message)
            case .failed(let reason): throw MCPError.connectionClosed("\(server): \(reason)")
            }
        } else if expiring {
            // A failed renewal sends the old value, and the server's answer decides.
            if case .authorization(let value, let credential, let expiresAt) = await shared("expiring", rejected: credential, challenge: nil) {
                hold(value, credential, expiresAt)
            }
        }
        return lock.withLock { value }
    }

    func refused(_ sent: String?, challenge: String?) async throws {
        let rejected = lock.withLock { sent != nil && sent == value ? credential : nil }
        switch await shared("unauthorized", rejected: rejected, challenge: challenge) {
        case .authorization(let value, let credential, let expiresAt): hold(value, credential, expiresAt)
        case .none: hold(nil, nil, nil)
        case .needsSignIn(let message):
            lock.withLock { needed = (rejected, message) }
            throw signInError(message)
        case .failed(let reason): throw MCPError.connectionClosed("\(server): \(reason)")
        }
    }

    func signInRequired(after sent: String?) -> MCPError {
        let message: String? = lock.withLock {
            let rejected = sent != nil && sent == value ? credential : nil
            let message = needed?.message
            needed = (rejected, message)
            return message
        }
        return signInError(message)
    }

    private func signInError(_ message: String?) -> MCPError {
        .signInRequired(message ?? "MCP server \"\(server)\" requires sign-in.")
    }

    private func hold(_ value: String?, _ credential: String?, _ expiresAt: Date?) {
        lock.withLock {
            self.asked = true
            self.value = value
            self.credential = credential
            self.expiresAt = expiresAt
            self.needed = nil
        }
    }

    private func shared(_ reason: String, rejected: String?, challenge: String?) async -> HostSignIns.Answer {
        let key = reason + "\u{0}" + (rejected ?? "")
        let task: Task<HostSignIns.Answer, Never> = lock.withLock {
            if let running = asking[key] { return running }
            let ask = self.ask
            let task = Task { await ask(reason, rejected, challenge) }
            asking[key] = task
            return task
        }
        let answer = await task.value
        lock.withLock { if asking[key] == task { asking[key] = nil } }
        return answer
    }
}

#endif
