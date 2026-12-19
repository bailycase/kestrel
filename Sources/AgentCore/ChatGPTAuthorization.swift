#if os(macOS)
import CryptoKit
import Foundation
import Network
import Security

struct ChatGPTAuthorization: Sendable {
    let verifier: String
    let nonce: String
    let state: String
    let registration: ChatGPTAccount.Registration?
    let hostID: String
    let askConsentAgain: Bool
    static let callbackPath = "/auth/callback"

    init(registration: ChatGPTAccount.Registration?, hostID: String, askConsentAgain: Bool = false) throws {
        self.registration = registration
        self.hostID = hostID
        self.askConsentAgain = askConsentAgain
        verifier = try Self.random()
        nonce = try Self.random()
        state = try Self.random()
    }

    private static func random() throws -> String {
        var buffer = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else {
            throw ChatGPTError("Could not start secure ChatGPT sign-in")
        }
        return ChatGPTIdentity.base64URL(Data(buffer))
    }

    func url(port: UInt16) -> URL {
        var url = URLComponents(string: ChatGPTAccount.issuer + "/api/accounts/authorize")!
        var params = [
            "client_id": registration?.clientID ?? ChatGPTAccount.initialClient, "ext_agent_host_id": hostID,
            "response_type": "code", "redirect_uri": Self.redirect(port), "scope": ChatGPTAccount.scope,
            "resource": ChatGPTAccount.resource, "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": ChatGPTIdentity.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))),
        ]
        if registration == nil { params["agent_name_hint"] = "Kestrel" }
        if askConsentAgain { params["prompt"] = "consent" }
        url.queryItems = params.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return url.url!
    }

    private static func redirect(_ port: UInt16) -> String { "http://127.0.0.1:\(port)\(callbackPath)" }

    struct Callback: Sendable, Equatable {
        let code: String
        let clientID: String
        let redirect: String
    }

    /// Ignore other requests on the loopback port, including stale or unsolicited callbacks.
    func parse(_ target: String, port: UInt16) throws -> Callback? {
        guard target.hasPrefix(Self.callbackPath + "?"),
              let params = URLComponents(string: "http://127.0.0.1" + target)?.queryItems else { return nil }
        var values: [String: String] = [:]
        for item in params {
            guard let value = item.value, values.updateValue(value, forKey: item.name) == nil else { return nil }
        }
        guard values["state"] == state else { return nil }
        if values["error"] != nil { throw ChatGPTError("ChatGPT sign-in was not authorized") }
        guard let code = values["code"], ChatGPTAccount.validToken(code) else {
            throw ChatGPTError("OpenAI did not return a sign-in code")
        }
        let returned = values["client_id"]
        let clientID: String
        if let registration {
            guard returned == nil || returned == registration.clientID else {
                throw ChatGPTError("ChatGPT returned a different OAuth registration")
            }
            clientID = registration.clientID
        } else {
            guard let returned, returned != ChatGPTAccount.initialClient, ChatGPTAccount.validToken(returned) else {
                throw ChatGPTError("OpenAI did not return an issued OAuth client ID")
            }
            clientID = returned
        }
        return Callback(code: code, clientID: clientID, redirect: Self.redirect(port))
    }

    /// A pasted redirect from a browser on another machine. It is held to the same
    /// state check as a loopback request, and must name this attempt's own port.
    func parsePasted(_ text: String, port: UInt16) throws -> Callback? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 8_192 else { return nil }
        let target: String
        if trimmed.contains("://") {
            guard let parts = URLComponents(string: trimmed), parts.scheme == "http",
                  parts.host == "127.0.0.1" || parts.host == "localhost", parts.port == Int(port),
                  parts.user == nil, parts.password == nil, parts.path == Self.callbackPath,
                  parts.fragment == nil, let query = parts.percentEncodedQuery else { return nil }
            target = Self.callbackPath + "?" + query
        } else if trimmed.hasPrefix("/") {
            target = trimmed
        } else {
            target = Self.callbackPath + "?" + (trimmed.hasPrefix("?") ? String(trimmed.dropFirst()) : trimmed)
        }
        return try parse(target, port: port)
    }

    private enum Event: Sendable { case ready(UInt16), callback(Callback), pasted(String) }
    private static let maxPastes = 32

    func authorize(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool, pasted: AsyncStream<String>? = nil,
                   timeout: Duration = .seconds(180)) async throws -> Callback {
        try Task.checkCancellation()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let (events, sink) = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(Self.maxPastes + 4))
        let queue = DispatchQueue(label: "kestrel.chatgpt.callback")
        listener.stateUpdateHandler = { [weak listener] status in
            switch status {
            case .ready:
                if let port = listener?.port { sink.yield(.ready(port.rawValue)) }
            case .failed: sink.finish(throwing: ChatGPTError("Could not listen for the ChatGPT browser callback"))
            case .cancelled: sink.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak listener] connection in
            guard let port = listener?.port else { connection.cancel(); return }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 3) { connection.cancel() }
            receiveRequest(connection) { line in
                let pieces = line.split(separator: " ", omittingEmptySubsequences: false)
                guard pieces.count == 3, pieces[0] == "GET", pieces[2] == "HTTP/1.1" || pieces[2] == "HTTP/1.0" else {
                    Self.reply(connection, accepted: false)
                    return
                }
                do {
                    guard let callback = try parse(String(pieces[1]), port: port.rawValue) else {
                        Self.reply(connection, accepted: false)
                        return
                    }
                    Self.reply(connection, accepted: true) { sink.yield(.callback(callback)); sink.finish() }
                } catch {
                    Self.reply(connection, accepted: false) { sink.finish(throwing: error) }
                }
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel(); sink.finish() }
        return try await withThrowingTaskGroup(of: Callback?.self) { group in
            group.addTask {
                var port: UInt16?
                var queued: [String] = []
                for try await event in events {
                    switch event {
                    case .ready(let ready):
                        port = ready
                        guard await openBrowser(url(port: ready)) else { throw ChatGPTError("Could not open the browser for ChatGPT sign-in") }
                        for text in queued { if let callback = try parsePasted(text, port: ready) { return callback } }
                        queued = []
                    case .pasted(let text):
                        if let port {
                            if let callback = try parsePasted(text, port: port) { return callback }
                        } else {
                            queued.append(text)
                        }
                    case .callback(let callback): return callback
                    }
                }
                try Task.checkCancellation()
                throw ChatGPTError("The ChatGPT sign-in callback closed")
            }
            if let pasted {
                group.addTask {
                    var count = 0
                    for await text in pasted {
                        count += 1
                        if count > Self.maxPastes { break }
                        sink.yield(.pasted(text))
                    }
                    return nil
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ChatGPTError("ChatGPT sign-in timed out. Try signing in again.")
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let callback = result { return callback }
            }
            throw CancellationError()
        }
    }

    private func receiveRequest(_ connection: NWConnection, buffer: Data = Data(),
                                handle: @escaping @Sendable (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, done, error in
            let bytes = buffer + (data ?? Data())
            guard error == nil, bytes.count <= 16_384 else { connection.cancel(); return }
            if let end = bytes.range(of: Data([13, 10])),
               let line = String(data: bytes[..<end.lowerBound], encoding: .utf8) {
                handle(line)
            } else if done {
                connection.cancel()
            } else {
                receiveRequest(connection, buffer: bytes, handle: handle)
            }
        }
    }

    private static func reply(_ connection: NWConnection, accepted: Bool, done: @escaping @Sendable () -> Void = {}) {
        let status = accepted ? "200 OK" : "400 Bad Request"
        let body = accepted ? "Return to Kestrel to finish ChatGPT sign-in." : "This callback was not accepted. Return to Kestrel."
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
            done()
        })
    }
}
#endif
