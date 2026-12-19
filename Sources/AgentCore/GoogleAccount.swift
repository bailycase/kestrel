#if os(macOS)
import Foundation

package actor GoogleAccount {
    package static let shared = GoogleAccount()
    private var cached: (String, Date)?

    package static func command(_ args: [String]) throws -> Process {
        try GoogleCloudCLI.standard.process(args)
    }

    /// Forget the short-lived token so the next request reads the current account.
    package func forgetToken() { cached = nil }

    package static func locallySignedIn() throws -> Bool {
        let process = try command(["list", "--filter=status:ACTIVE", "--format=value(status)", "--quiet"])
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ProviderRoute.Invalid("Cannot check Google sign-in") }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).contains("ACTIVE")
    }

    package func accessToken(rejecting rejected: String? = nil) throws -> String {
        if let (token, expiry) = cached, expiry > Date(), token != rejected { return token }
        cached = nil
        let process = try Self.command(["print-access-token", "--quiet"])
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !token.isEmpty, token != rejected, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ProviderError.unauthorized(status: 401, body: "Run kestrel login gemini")
        }
        cached = (token, Date().addingTimeInterval(120))
        return token
    }
}

/// Kestrel's own Google Cloud CLI configuration, driven without a terminal. Another gcloud
/// configuration on this Mac is never read or changed.
package struct GoogleCloudCLI: Sendable {
    package let executable: URL?
    package let configDirectory: URL
    /// A host-supplied tool that opens URLs. gcloud runs it in place of launching a browser, so the host decides.
    private let noOpBrowser = "/usr/bin/true"

    package static let standard = GoogleCloudCLI(
        executable: nil,
        configDirectory: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Kestrel/GoogleCloud", isDirectory: true))

    package init(executable: URL?, configDirectory: URL) {
        self.executable = executable
        self.configDirectory = configDirectory
    }

    package func process(_ args: [String], browser: String? = nil) throws -> Process {
        let process = Process()
        guard let path = executable?.path ?? ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud",
                                              NSHomeDirectory() + "/google-cloud-sdk/bin/gcloud"].first(where: FileManager.default.isExecutableFile),
              FileManager.default.isExecutableFile(atPath: path) else {
            throw ProviderRoute.Invalid("Install Google Cloud CLI before using Gemini")
        }
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["auth"] + args
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("CLOUDSDK_") && !$0.key.hasPrefix("GOOGLE_") && !$0.key.hasSuffix("_API_KEY") && $0.key != "BROWSER"
        }
        env["CLOUDSDK_CONFIG"] = configDirectory.path
        if let browser { env["BROWSER"] = browser }
        process.environment = env
        return process
    }

    package struct Failure: Error, CustomStringConvertible {
        package let description: String
    }

    /// The active account's address, or nil when nobody is signed in here.
    package func activeAccount(timeout: Duration = .seconds(30)) async throws -> String? {
        let result = try await run(["list", "--filter=status:ACTIVE", "--format=value(account)", "--quiet"],
                                   timeout: timeout, onStandardError: nil)
        guard result.status == 0 else { throw Failure(description: "Cannot check Google sign-in") }
        let account = result.output.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return account.flatMap { $0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } ? nil : $0 }
    }

    /// Runs `gcloud auth login` with no terminal. gcloud serves its own loopback redirect; `openBrowser`
    /// receives the Google URL it prints. Cancelling, a timeout, or a failure ends gcloud and leaves existing accounts alone.
    package func signIn(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool,
                        timeout: Duration = .seconds(300)) async throws -> String {
        let opened = OpenedFlag()
        let result = try await run(["login", "--brief", "--quiet"], timeout: timeout, browser: noOpBrowser) { text in
            guard !opened.value, let url = Self.authorizationURL(in: text) else { return .keepGoing }
            opened.value = true
            return await openBrowser(url) ? .keepGoing : .stop
        }
        if result.stoppedByHandler { throw Failure(description: "Could not open the browser for Google Cloud sign-in") }
        guard result.status == 0 else { throw Failure(description: "Google Cloud sign-in did not finish") }
        guard let account = try await activeAccount(timeout: .seconds(30)) else {
            throw Failure(description: "Google Cloud sign-in did not finish")
        }
        return account
    }

    package func signOut(timeout: Duration = .seconds(60)) async throws {
        let result = try await run(["revoke", "--all", "--quiet"], timeout: timeout, onStandardError: nil)
        guard result.status == 0 else { throw Failure(description: "Could not sign out of Google Cloud") }
    }

    package static func authorizationURL(in text: String) -> URL? {
        for token in text.split(whereSeparator: \.isWhitespace) where token.hasPrefix("https://accounts.google.com/") {
            if let url = URL(string: String(token)), url.scheme == "https", url.host == "accounts.google.com",
               url.user == nil, url.password == nil { return url }
        }
        return nil
    }

    private final class OpenedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return flag }
            set { lock.lock(); flag = newValue; lock.unlock() }
        }
    }

    enum Progress { case keepGoing, stop }

    struct Result { var status: Int32; var output: String; var stoppedByHandler = false }

    /// Output goes to private files, not pipes: nothing can block on a full pipe, nothing is held open by a
    /// stray child, and the files are removed on every exit path. The child is ended if the caller is cancelled.
    func run(_ args: [String], timeout: Duration, browser: String? = nil,
             onStandardError: (@Sendable (String) async -> Progress)?) async throws -> Result {
        try Task.checkCancellation()
        let process = try process(args, browser: browser)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-gcloud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let outURL = scratch.appendingPathComponent("out"), errURL = scratch.appendingPathComponent("err")
        for url in [outURL, errURL] {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw Failure(description: "Could not run Google Cloud CLI")
            }
        }
        let out = try FileHandle(forWritingTo: outURL), err = try FileHandle(forWritingTo: errURL)
        defer { try? out.close(); try? err.close() }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        try process.run()
        var stopped = false
        do {
            let deadline = ContinuousClock.now + timeout
            var offset = 0
            while process.isRunning {
                if ContinuousClock.now >= deadline { throw Failure(description: "Google Cloud CLI timed out") }
                if let onStandardError {
                    let data = (try? Data(contentsOf: errURL)) ?? Data()
                    if data.count > offset {
                        let text = String(decoding: data.suffix(from: offset), as: UTF8.self)
                        offset = data.count
                        if await onStandardError(text) == .stop { stopped = true; break }
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            await Self.end(process)
            throw error
        }
        if stopped || Task.isCancelled { await Self.end(process) }
        try Task.checkCancellation()
        let output = String(decoding: (try? Data(contentsOf: outURL)) ?? Data(), as: UTF8.self)
        return Result(status: stopped ? -1 : process.terminationStatus, output: output, stoppedByHandler: stopped)
    }

    /// Ends a child even when the calling task is already cancelled: the wait runs in its own task.
    private static func end(_ process: Process) async {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        await Task {
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { kill(pid, SIGKILL) }
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        }.value
    }
}

/// Gemini models that the configured Google Cloud project can be asked for, from Google's publisher catalog.
package enum GeminiCatalog {
    package static let publisherModels = URL(string: "https://aiplatform.googleapis.com/v1beta1/publishers/google/models")!

    package static func ids(token: String, project: String, session: URLSession = ChatGPTHTTP.session,
                            catalog: URL = publisherModels) async throws -> [String] {
        struct Page: Decodable {
            struct Model: Decodable { let name: String }
            let publisherModels: [Model]?
            let nextPageToken: String?
        }
        var ids = [String]()
        var seen = Set<String>()
        var tokens = Set<String>()
        var pageToken: String?
        var remaining = 8 * 1024 * 1024
        for _ in 0..<10 {
            var url = catalog
            url.append(queryItems: [URLQueryItem(name: "pageSize", value: "100")] +
                       (pageToken.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? []))
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(project, forHTTPHeaderField: "x-goog-user-project")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, status) = try await ChatGPTHTTP.data(request, session: session, maxBytes: remaining)
            guard status == 200 else { throw ProviderRoute.Invalid("Catalog HTTP \(status)", status: status) }
            remaining -= data.count
            let page = try JSONDecoder().decode(Page.self, from: data)
            for model in page.publisherModels ?? [] {
                let name = String(model.name.split(separator: "/").last ?? "")
                guard name.hasPrefix("gemini"), name.utf8.count <= 128,
                      name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }),
                      seen.insert(name).inserted else { continue }
                ids.append("google/" + name)
            }
            guard let next = page.nextPageToken, !next.isEmpty else { return ids }
            guard remaining > 0, tokens.insert(next).inserted else { throw ProviderRoute.Invalid("Invalid catalog cursor") }
            pageToken = next
        }
        throw ProviderRoute.Invalid("Too many catalog pages")
    }
}
#endif
