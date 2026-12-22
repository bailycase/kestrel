#if os(macOS)
import Darwin
import Foundation
import Security

// Only this transport ever receives ChatGPT account credentials. In particular,
// an HTTP redirect cannot forward a bearer token or replay a token exchange.
package enum ChatGPTHTTP {
    package static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func data(_ request: URLRequest, session: URLSession, maxBytes: Int = 256 * 1024) async throws -> (Data, Int) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw ChatGPTError("OpenAI returned no HTTP response") }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maxBytes else { throw ChatGPTError("OpenAI account response exceeded its size limit") }
            body.append(byte)
        }
        return (body, status)
    }
}

package struct ChatGPTError: Error, CustomStringConvertible {
    package let description: String
    init(_ description: String) { self.description = description }
}

/// Commands and provider calls use the same private, cross-process account store.
/// Authentication is explicit; a failure never falls back to a billable API key.
package struct ChatGPTAccount: Sendable {
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let initialClient = "dynamic_agent_client"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    private static let planScopes: Set<String> = ["resource.invoke", "chatgpt.tokens.use.direct"]
    private static let tokenURL = URL(string: issuer + "/api/accounts/oauth/token")!
    private static let keysURL = URL(string: issuer + "/.well-known/jwks.json")!
    private static let revokeURL = URL(string: issuer + "/api/accounts/oauth/revoke")!
    private let store: ChatGPTAccountStore
    private let customSession: URLSession?
    private var session: URLSession { customSession ?? ChatGPTHTTP.session }

    package init() {
        let directory = CredentialProfile.current.root.appendingPathComponent("OpenAI", isDirectory: true)
        self.init(directory: directory, session: nil)
    }

    package init(directory: URL, session: URLSession?) {
        store = ChatGPTAccountStore(directory: directory)
        self.customSession = session
    }

    struct Registration: Codable, Equatable, Sendable {
        var clientID: String
        var subject: String
        var email: String?
    }

    struct Tokens: Codable, Equatable, Sendable {
        var access: String
        var refresh: String?
        var id: String?
        var scopes: Set<String>
        var expiresAt: Date
        var earliestRefreshAt: Date?

        var hasPlan: Bool { ChatGPTAccount.planScopes.isSubset(of: scopes) }
    }

    struct State: Codable, Equatable, Sendable {
        var hostID = "urn:uuid:\(UUID().uuidString.lowercased())"
        var registration: Registration?
        var tokens: Tokens?
    }

    package struct Status: Sendable {
        package let email: String?
        package let planAuthorized: Bool

        init(email: String?, planAuthorized: Bool) {
            self.email = email
            self.planAuthorized = planAuthorized
        }
    }

    package struct Model: Decodable, Sendable {
        package let slug: String
        package let displayName: String
        let visibility: String
        enum CodingKeys: String, CodingKey { case slug, displayName = "display_name", visibility }
    }

    private struct Models: Decodable { let models: [Model] }

    /// With `requirePlan`, tokens that lack plan usage never replace tokens that have it.
    package func signIn(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool, pasted: AsyncStream<String>? = nil,
                        requirePlan: Bool = false, timeout: Duration = .seconds(180)) async throws -> Status {
        let snapshot = try await store.locked { state in
            if let state { return state }
            let state = State()
            try store.save(state)
            return state
        }
        let attempt = try ChatGPTAuthorization(registration: snapshot.registration, hostID: snapshot.hostID,
                                               askConsentAgain: snapshot.tokens?.hasPlan == false)
        let callback = try await attempt.authorize(openBrowser: openBrowser, pasted: pasted, timeout: timeout)
        let (data, status) = try await form(Self.tokenURL, [
            "grant_type": "authorization_code", "client_id": callback.clientID, "code": callback.code,
            "code_verifier": attempt.verifier, "redirect_uri": callback.redirect, "resource": Self.resource,
        ])
        guard status == 200 else { throw ChatGPTError("OpenAI did not accept the sign-in code (HTTP \(status)). Try signing in again.") }
        let tokens = try Self.decodeTokens(data)
        guard let id = tokens.id else { throw ChatGPTError("OpenAI did not return an identity token") }
        let (keys, keysStatus) = try await ChatGPTHTTP.data(URLRequest(url: Self.keysURL, timeoutInterval: 20), session: session)
        guard keysStatus == 200 else { throw ChatGPTError("Could not verify the ChatGPT identity (HTTP \(keysStatus))") }
        let account = try ChatGPTIdentity.verify(id, keys: keys, clientID: callback.clientID, nonce: attempt.nonce)
        if let registration = snapshot.registration, registration.subject != account.subject {
            throw ChatGPTError("This sign-in does not match the saved ChatGPT account")
        }
        return try await store.locked { current in
            guard let current, current.hostID == snapshot.hostID, current.registration == snapshot.registration,
                  current.tokens?.refresh == snapshot.tokens?.refresh, current.tokens?.id == snapshot.tokens?.id else {
                throw ChatGPTError("The saved ChatGPT connection changed during sign-in. Try again.")
            }
            if requirePlan, !tokens.hasPlan, current.tokens?.hasPlan == true {
                throw ChatGPTError("ChatGPT plan usage wasn't authorized. Your previous sign-in is unchanged.")
            }
            try Task.checkCancellation()
            var next = current
            next.registration = Registration(clientID: callback.clientID, subject: account.subject, email: account.email)
            next.tokens = tokens
            try store.save(next)
            return Status(email: account.email, planAuthorized: tokens.hasPlan)
        }
    }

    // Hold the process-wide file lock until the rotated token set is on disk.
    func accessToken() async throws -> String {
        try await store.locked { saved in
            guard var state = saved, let registration = state.registration, let tokens = state.tokens else {
                throw ProviderError.unauthorized(status: 401, body: "Run `kestrel login openai` to connect your ChatGPT plan.")
            }
            guard tokens.hasPlan else {
                throw ProviderError.unauthorized(status: 403, body: "ChatGPT plan usage wasn't authorized. Run `kestrel login openai` to enable it.")
            }
            let now = Date()
            if tokens.expiresAt.timeIntervalSince(now) > 60 ||
                (tokens.expiresAt > now && (tokens.earliestRefreshAt ?? .distantPast) > now) {
                return tokens.access
            }
            guard let refresh = tokens.refresh else {
                throw ProviderError.unauthorized(status: 401, body: "ChatGPT sign-in expired. Run `kestrel login openai` again.")
            }
            let (data, status) = try await form(Self.tokenURL, [
                "grant_type": "refresh_token", "client_id": registration.clientID,
                "refresh_token": refresh, "resource": Self.resource,
            ])
            guard status == 200 else {
                let envelope = try? JSONValue.parse(data)
                let code = envelope?["error"]?.stringValue ?? envelope?["error"]?["code"]?.stringValue
                if ["invalid_grant", "invalid_client", "invalid_token", "revoked_token"].contains(code ?? "") {
                    state.tokens = nil
                    try store.save(state)
                    throw ProviderError.unauthorized(status: 401, body: "ChatGPT access ended. Run `kestrel login openai` again.")
                }
                throw ChatGPTError("Could not renew ChatGPT sign-in (HTTP \(status)). Try again later.")
            }
            let renewed = try Self.decodeTokens(data, replacing: tokens)
            state.tokens = renewed
            try store.save(state)
            guard renewed.hasPlan else {
                throw ProviderError.unauthorized(status: 403, body: "ChatGPT plan access is no longer authorized. Sign in again to enable it.")
            }
            return renewed.access
        }
    }

    package func localPlanAuthorized() async throws -> Bool {
        try await store.locked { state in
            guard let tokens = state?.tokens, state?.registration != nil else { return false }
            return tokens.hasPlan && (tokens.expiresAt > Date() || tokens.refresh != nil)
        }
    }

    /// What is saved on this Mac, without contacting OpenAI. Nil when plan usage is not authorized.
    package func localStatus() async throws -> Status? {
        try await store.locked { state in
            guard let tokens = state?.tokens, let registration = state?.registration,
                  tokens.hasPlan, tokens.expiresAt > Date() || tokens.refresh != nil else { return nil }
            return Status(email: registration.email, planAuthorized: true)
        }
    }

    package func models() async throws -> [Model] {
        var request = URLRequest(url: URL(string: Self.resource + "/models")!, timeoutInterval: 20)
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        // Model descriptions can exceed the smaller limit used for OAuth replies.
        let (data, status) = try await ChatGPTHTTP.data(request, session: session, maxBytes: 8 * 1024 * 1024)
        guard status == 200 else {
            throw OpenAIResponsesProvider.responseError((try? JSONValue.parse(data))?["error"], status: status)
        }
        guard let catalog = try? JSONDecoder().decode(Models.self, from: data) else {
            throw ChatGPTError("OpenAI returned an invalid ChatGPT model catalog")
        }
        return catalog.models.filter { model in
            model.visibility == "list" && (1...128).contains(model.slug.utf8.count) &&
                model.slug.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
    }

    // Clear locally even if remote revocation cannot be confirmed. Preserve the
    // registration so the next sign-in reuses the issued OAuth client ID.
    package func signOut() async throws -> Bool {
        try await store.locked { saved in
            guard var state = saved, let registration = state.registration, let tokens = state.tokens else { return true }
            state.tokens = nil
            try store.save(state)
            guard let refresh = tokens.refresh else { return true }
            do {
                let (_, status) = try await form(Self.revokeURL, ["client_id": registration.clientID,
                                                                 "token": refresh, "token_type_hint": "refresh_token"])
                return status == 200
            } catch { return false }
        }
    }

    private func form(_ url: URL, _ fields: [String: String]) async throws -> (Data, Int) {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ value: String) -> String { value.addingPercentEncoding(withAllowedCharacters: unreserved)! }
        let body = fields.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return try await ChatGPTHTTP.data(request, session: session)
    }

    static func decodeTokens(_ data: Data, replacing old: Tokens? = nil, now: Date = Date()) throws -> Tokens {
        let value = try? JSONValue.parse(data)
        let invalid = ChatGPTError("OpenAI returned an invalid ChatGPT token response")
        guard value?["token_type"]?.stringValue?.lowercased() == "bearer",
              let access = value?["access_token"]?.stringValue, validToken(access),
              let ttl = value?["expires_in"]?.doubleValue, ttl.isFinite, ttl > 0, ttl <= 86_400 else { throw invalid }
        let refresh = value?["refresh_token"]?.stringValue
        let id = value?["id_token"]?.stringValue
        guard refresh.map(validToken) != false, id.map(validToken) != false,
              old == nil || refresh != nil else { throw invalid }
        let scopes: Set<String>
        if let scope = value?["scope"]?.stringValue {
            scopes = Set(scope.split(whereSeparator: \.isWhitespace).map(String.init))
        } else if let old {
            scopes = old.scopes
        } else { throw invalid }
        // The initial, verified identity token stays associated with this registration.
        let earliest = value?["earliest_refresh_at"]?.doubleValue.map(Date.init(timeIntervalSince1970:))
        return Tokens(access: access, refresh: refresh, id: old?.id ?? id, scopes: scopes,
                      expiresAt: now.addingTimeInterval(ttl), earliestRefreshAt: earliest)
    }

    static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 65_536 && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct ChatGPTAccountStore: Sendable {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("account.json") }
    private var lockFile: URL { directory.appendingPathComponent("account.lock") }
    private let storageError = ChatGPTError("Could not safely read or write the private Kestrel ChatGPT account store")

    func locked<T>(_ action: (ChatGPTAccount.State?) async throws -> T) async throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw storageError }
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw storageError }
        defer { close(fd) }
        try checkPrivateFile(fd)
        let deadline = ContinuousClock.now + .seconds(40)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else { throw storageError }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        return try await action(load())
    }

    private func checkPrivateFile(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1 else { throw storageError }
    }

    private func load() throws -> ChatGPTAccount.State? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw storageError }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try checkPrivateFile(fd)
        guard let data = try handle.read(upToCount: 256 * 1024 + 1), data.count <= 256 * 1024,
              let state = try? JSONDecoder().decode(ChatGPTAccount.State.self, from: data) else { throw storageError }
        return state
    }

    // Called only with the cross-process lock held; never creates a readable temp file.
    func save(_ state: ChatGPTAccount.State) throws {
        let temp = directory.appendingPathComponent(".account-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw storageError }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); unlink(temp.path) }
        try handle.write(contentsOf: JSONEncoder().encode(state))
        try handle.synchronize()
        guard rename(temp.path, file.path) == 0 else { throw storageError }
    }
}

struct ChatGPTIdentity: Sendable {
    let subject: String
    let email: String?

    static func verify(_ jwt: String, keys: Data, clientID: String, nonce: String, now: Date = Date()) throws -> Self {
        let error = ChatGPTError("OpenAI's ChatGPT identity token could not be verified")
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let headerData = decodeBase64URL(parts[0]), let claimsData = decodeBase64URL(parts[1]),
              let signature = decodeBase64URL(parts[2]),
              let header = try? JSONValue.parse(headerData), header["alg"]?.stringValue == "RS256", header["crit"] == nil,
              let keyID = header["kid"]?.stringValue, !keyID.isEmpty,
              case .array(let keySet) = (try? JSONValue.parse(keys))?["keys"] else { throw error }
        let matching = keySet.filter { $0["kid"]?.stringValue == keyID }
        guard matching.count == 1, let jwk = matching.first,
              jwk["kty"]?.stringValue == "RSA", jwk["use"]?.stringValue == "sig", jwk["alg"]?.stringValue == "RS256",
              let n = jwk["n"]?.stringValue.flatMap(decodeBase64URL), (256...1_024).contains(n.count),
              let e = jwk["e"]?.stringValue.flatMap(decodeBase64URL), (1...8).contains(e.count) else { throw error }
        let keyBytes = der(0x30, derInteger(n) + derInteger(e))
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let key = SecKeyCreateWithData(keyBytes as CFData, attrs, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil),
              let claims = try? JSONValue.parse(claimsData), claims["iss"]?.stringValue == ChatGPTAccount.issuer,
              claims["nonce"]?.stringValue == nonce, let subject = claims["sub"]?.stringValue, !subject.isEmpty,
              let expiry = claims["exp"]?.doubleValue, expiry.isFinite, expiry > now.timeIntervalSince1970 else { throw error }
        let audience = claims["aud"]
        let azp = claims["azp"]?.stringValue
        guard audience == .string(clientID) || audience == .array([.string(clientID)]),
              azp == nil || azp == clientID else { throw error }
        let email = claims["email"]?.stringValue.flatMap { email in
            email.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } ? nil : email
        }
        return Self(subject: subject, email: email)
    }

    static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ string: String) -> Data? {
        guard !string.isEmpty, string.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let base = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4))
    }

    private static func derInteger(_ content: Data) -> Data {
        let value = Data(content.drop(while: { $0 == 0 }))
        return der(0x02, value.isEmpty || value[0] & 0x80 != 0 ? Data([0]) + value : value)
    }

    private static func der(_ tag: UInt8, _ content: Data) -> Data {
        if content.count < 128 { return Data([tag, UInt8(content.count)]) + content }
        var n = content.count
        var length: [UInt8] = []
        while n > 0 {
            length.insert(UInt8(n & 255), at: 0)
            n >>= 8
        }
        return Data([tag, 0x80 | UInt8(length.count)] + length) + content
    }
}
#endif
