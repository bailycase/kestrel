#if os(macOS)
import Foundation

// Requests that carry a helper's credential never follow redirects or keep cookies.
enum AnthropicHTTP {
    static let apiVersion = "2023-06-01"

    static let session: URLSession = {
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
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw AnthropicError("Anthropic returned no HTTP response")
        }
        var body = Data()
        for try await byte in bytes {
            guard body.count < maxBytes else {
                throw AnthropicError("Anthropic's response exceeded its size limit")
            }
            body.append(byte)
        }
        return (body, status)
    }
}

package struct AnthropicError: Error, CustomStringConvertible, Equatable {
    package let description: String
    package init(_ description: String) { self.description = description }
}

/// What a credential helper hands Kestrel for one Anthropic request. The token goes to
/// api.anthropic.com as a bearer token and nowhere else.
package struct AnthropicCredential: Sendable, Equatable {
    package let token: String
    /// Extra request headers the credential needs, such as an `anthropic-beta` value.
    package let headers: [String: String]
    /// A system block the credential requires ahead of Kestrel's own prompt.
    package let systemPrefix: String?
    let expiresAt: Date?

    /// Headers a helper may not set: they belong to Kestrel's transport or would change the credential.
    static let reservedHeaders: Set<String> = [
        "authorization", "x-api-key", "host", "content-length", "content-type", "accept", "anthropic-version",
    ]

    init(token: String, headers: [String: String] = [:], systemPrefix: String? = nil, expiresAt: Date? = nil) {
        self.token = token
        self.headers = headers
        self.systemPrefix = systemPrefix
        self.expiresAt = expiresAt
    }

    /// Decodes a helper's `token` reply: `{"token", "expiresAt"?, "headers"?, "systemPrefix"?}`.
    static func decode(_ data: Data) throws -> AnthropicCredential {
        let invalid = AnthropicError("The Anthropic credential helper returned an invalid reply")
        guard let value = try? JSONValue.parse(data), case .object(let fields) = value,
              let token = fields["token"]?.stringValue, printable(token, limit: 65_536) else { throw invalid }
        var headers: [String: String] = [:]
        if let raw = fields["headers"] {
            guard case .object(let pairs) = raw, pairs.count <= 16 else { throw invalid }
            for (name, value) in pairs {
                guard let text = value.stringValue, printable(text, limit: 4_096, allowingSpace: true),
                      !name.isEmpty, name.utf8.count <= 64,
                      name.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
                      !reservedHeaders.contains(name.lowercased()) else { throw invalid }
                headers[name] = text
            }
        }
        var prefix: String?
        if let raw = fields["systemPrefix"] {
            guard let text = raw.stringValue, text.utf8.count <= 8_192 else { throw invalid }
            prefix = text.isEmpty ? nil : text
        }
        var expiresAt: Date?
        if let raw = fields["expiresAt"] {
            guard let seconds = raw.doubleValue, seconds.isFinite, seconds > 0 else { throw invalid }
            expiresAt = Date(timeIntervalSince1970: seconds)
        }
        return AnthropicCredential(token: token, headers: headers, systemPrefix: prefix, expiresAt: expiresAt)
    }

    private static func printable(_ value: String, limit: Int, allowingSpace: Bool = false) -> Bool {
        !value.isEmpty && value.utf8.count <= limit
            && value.utf8.allSatisfy { (33...126).contains($0) || (allowingSpace && $0 == 32) }
    }
}

/// An executable the person installs to supply Anthropic credentials Kestrel does not manage itself:
/// a short-lived token from a gateway, a vault, or their own sign-in. Kestrel runs it with one word:
///
/// - `token` prints one JSON object on stdout (see `AnthropicCredential.decode`).
/// - `login` and `logout` run attached to the terminal, for `kestrel login|logout anthropic`.
/// - `status` exits 0 when `token` is expected to succeed without asking the person anything.
///
/// A failure exits nonzero, and its stderr is shown as the reason.
package struct AnthropicCredentialHelper: Sendable {
    package static let environmentKey = "KESTREL_ANTHROPIC_HELPER"
    package static let defaultPath = "Library/Application Support/Kestrel/Helpers/anthropic"
    package static let missing = "Set ANTHROPIC_API_KEY to use Anthropic models."

    package let executable: URL
    private let cache = CredentialCache()

    /// The helper named by `KESTREL_ANTHROPIC_HELPER`, else the one at the default path. Nil unless it is
    /// a regular executable file that this user owns and nobody else can write.
    package static func installed(environment: [String: String] = ProcessInfo.processInfo.environment) -> AnthropicCredentialHelper? {
        let path: String
        if Bundle.main.bundleURL.pathExtension == "app" {
            // An embedded engine must not run the CLI's helper or inherit its override.
            path = CredentialProfile.current.root.appendingPathComponent("Helpers/anthropic").path
        } else {
            path = environment[environmentKey].flatMap { $0.isEmpty ? nil : $0 }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(defaultPath).path
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, access(url.path, X_OK) == 0 else { return nil }
        return AnthropicCredentialHelper(executable: url)
    }

    package init(executable: URL) { self.executable = executable }

    /// The helper's current credential. One with an `expiresAt` is reused until a minute before it.
    package func credential() async throws -> AnthropicCredential {
        if let cached = await cache.valid() { return cached }
        let result = try await Self.capture(executable, "token", timeout: 60)
        guard result.status == 0 else {
            let reason = String(decoding: result.error.prefix(1_024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ProviderError.unauthorized(status: 401, body: reason.isEmpty
                ? "The Anthropic credential helper has no credential. Run `kestrel login anthropic`." : reason)
        }
        let credential = try AnthropicCredential.decode(result.output)
        await cache.store(credential)
        return credential
    }

    /// Whether the helper says it can supply a credential without asking the person anything.
    package func ready() async -> Bool {
        (try? await Self.capture(executable, "status", timeout: 10))?.status == 0
    }

    /// `login` or `logout`: replaces this process with the helper, so it reads the terminal directly.
    /// `Process` starts its child in a process group of its own, which a terminal refuses input.
    /// Returns only when the helper could not be started.
    package func interactive(_ word: String) -> AnthropicError {
        let strings = [executable.path, word]
        var arguments = strings.map { strdup($0) }
        defer { for argument in arguments { free(argument) } }
        guard arguments.allSatisfy({ $0 != nil }) else {
            return AnthropicError("Could not prepare the Anthropic credential helper arguments")
        }
        arguments.append(nil)
        execv(executable.path, arguments)
        return AnthropicError("Could not run the Anthropic credential helper")
    }

    package struct Model: Decodable, Sendable {
        package let id: String
        package let displayName: String?
        enum CodingKeys: String, CodingKey { case id, displayName = "display_name" }
    }

    /// The models the helper's credential can use.
    package func models(session: URLSession = AnthropicHTTP.session) async throws -> [Model] {
        struct Models: Decodable { let data: [Model] }
        let credential = try await credential()
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=100")!, timeoutInterval: 20)
        for (name, value) in credential.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue(AnthropicHTTP.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, status) = try await AnthropicHTTP.data(request, session: session, maxBytes: 8 * 1024 * 1024)
        guard status == 200 else {
            throw AnthropicError("Anthropic did not accept the model catalog request (HTTP \(status))")
        }
        guard let catalog = try? JSONDecoder().decode(Models.self, from: data) else {
            throw AnthropicError("Anthropic returned an invalid model catalog")
        }
        return catalog.data.filter { model in
            !model.id.isEmpty && model.id.utf8.count <= 128 && model.id.utf8.allSatisfy { (33...126).contains($0) }
        }
    }

    private actor CredentialCache {
        private var current: AnthropicCredential?

        func valid() -> AnthropicCredential? {
            guard let current, let expiresAt = current.expiresAt, expiresAt.timeIntervalSinceNow > 60 else { return nil }
            return current
        }

        func store(_ credential: AnthropicCredential) { current = credential }
    }

    /// Runs the helper with one word and no stdin, keeping at most 256 KiB of stdout and 4 KiB of stderr.
    private static func capture(_ executable: URL, _ word: String, timeout: TimeInterval) async throws
        -> (status: Int32, output: Data, error: Data) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                let output = Pipe(), error = Pipe()
                process.executableURL = executable
                process.arguments = [word]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = error
                do { try process.run() } catch {
                    continuation.resume(throwing: AnthropicError("Could not run the Anthropic credential helper"))
                    return
                }
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                // Drain both pipes to their end so a helper that writes more than a pipe holds can still exit.
                let errorBytes = Drained()
                let reader = DispatchGroup()
                DispatchQueue.global().async(group: reader) {
                    errorBytes.set(error.fileHandleForReading.readDataToEndOfFile().prefix(4_096))
                }
                let outputBytes = output.fileHandleForReading.readDataToEndOfFile()
                reader.wait()
                process.waitUntilExit()
                deadline.cancel()
                guard outputBytes.count <= 256 * 1024 else {
                    continuation.resume(throwing: AnthropicError("The Anthropic credential helper returned an invalid reply"))
                    return
                }
                continuation.resume(returning: (process.terminationStatus, outputBytes, errorBytes.get()))
            }
        }
    }

    private final class Drained: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        func set(_ value: Data) { lock.lock(); bytes = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return bytes }
    }
}
#endif
