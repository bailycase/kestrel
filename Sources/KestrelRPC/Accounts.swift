#if os(macOS)
import AgentCore
import Foundation

/// Why an account call failed, in words that are safe to show: never a token, key or response body.
public struct KestrelAccountError: Error, LocalizedError, CustomStringConvertible, Sendable {
    public enum Kind: Sendable, Equatable {
        /// The provider refused the credential.
        case rejected
        /// The key is empty or has characters that cannot be sent in a header.
        case invalidKey
        /// No sign-in or key check exists for this provider ID.
        case unsupportedProvider
        /// The provider or the Google Cloud CLI could not be reached or run.
        case unavailable
        case failed
    }

    public let kind: Kind
    public let message: String
    public var description: String { message }
    public var errorDescription: String? { message }

    init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }
}

/// Sign-in for the accounts Kestrel can use, for a host's settings screen. Credentials stay in Kestrel's own
/// private stores; nothing here prints, logs, or returns a token. Every call can be cancelled by cancelling its task.
public enum KestrelAccounts {
    public static func savedProviders() throws -> Set<String> { try CredentialProfile.current.configured() }
    public static func savedKey(_ id: String) -> String? { CredentialProfile.current.key(id) }
    public static func storeValidatedKey(_ key: String, provider: String) throws {
        try CredentialProfile.current.save(key, for: provider)
    }
    public static func removeKey(_ id: String) throws { try CredentialProfile.current.remove(id) }

    /// Return only keys needed for this invocation. The RPC stream cannot request other keys.
    public static func launchKeys(arguments: [String], read: (String) -> String? = savedKey) -> [String: String] {
        let providers: [String]
        if arguments == ["--list-models"] {
            providers = Array(ProviderRoute.trustedEndpoints.keys)
        } else if let i = arguments.firstIndex(of: "--provider"), i + 1 < arguments.count,
                  !arguments.contains("--base-url"), !arguments.contains("--api-key"),
                  ProviderRoute.trustedEndpoints[arguments[i+1]] != nil {
            providers = [arguments[i+1]]
        } else { return [:] }
        var keys: [String: String] = [:]
        for id in providers { keys[id] = read(id) }
        return keys
    }

    // MARK: ChatGPT

    /// The signed-in ChatGPT account's email, "ChatGPT" if it has none on file, or nil when plan usage is not authorized.
    public static func chatGPTEmail() async throws -> String? {
        try await chatGPTEmail(account: ChatGPTAccount())
    }

    /// Opens ChatGPT sign-in through `openBrowser` and returns the account's email, or "ChatGPT" if it has none.
    /// On failure or cancellation any earlier sign-in is left as it was.
    public static func signInChatGPT(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool) async throws -> String {
        try await signInChatGPT(account: ChatGPTAccount(), openBrowser: openBrowser, callback: nil)
    }

    /// As above, and a browser on another machine can finish sign-in too: send the address it was redirected to
    /// (`http://127.0.0.1:PORT/auth/callback?...`) on `callback`. It must carry this attempt's state, or it is ignored.
    public static func signInChatGPT(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool,
                                     callback: AsyncStream<String>) async throws -> String {
        try await signInChatGPT(account: ChatGPTAccount(), openBrowser: openBrowser, callback: callback)
    }

    /// Clears ChatGPT credentials on this Mac, and asks OpenAI to revoke the session. An unconfirmed revocation
    /// does not keep the account signed in here.
    public static func signOutChatGPT() async throws {
        try await signOutChatGPT(account: ChatGPTAccount())
    }

    // MARK: Google Cloud

    /// Whether the Google Cloud CLI is installed where Kestrel looks for it.
    public static var googleCloudCLIInstalled: Bool { (try? GoogleCloudCLI.standard.process(["list"])) != nil }

    /// The Google account Kestrel is signed in with, or nil. This is Kestrel's own Cloud CLI configuration; the
    /// one a person uses in Terminal is never read or changed.
    public static func googleCloudEmail() async throws -> String? {
        try await googleCloudEmail(cli: .standard)
    }

    /// Signs in with the installed Cloud CLI and no terminal. `openBrowser` gets Google's sign-in address.
    public static func signInGoogleCloud(openBrowser: @escaping @MainActor @Sendable (URL) -> Bool) async throws -> String {
        try await signInGoogleCloud(cli: .standard, openBrowser: openBrowser)
    }

    /// Revokes every account in Kestrel's own Cloud CLI configuration.
    public static func signOutGoogleCloud() async throws {
        try await signOutGoogleCloud(cli: .standard)
    }

    // MARK: API keys

    /// Checks `key` against an authenticated provider endpoint.
    /// Returns when the provider accepts it. The key is sent only to that provider's fixed endpoint, is never
    /// stored, and appears in no error.
    public static func validateKey(_ key: String, provider: String) async throws {
        try await validateKey(key, provider: provider, session: ChatGPTHTTP.session)
    }

    // MARK: Implementation, with its collaborators injectable for tests

    static func chatGPTEmail(account: ChatGPTAccount) async throws -> String? {
        do {
            guard let status = try await account.localStatus() else { return nil }
            return label(status.email)
        } catch { throw describe(error) }
    }

    static func signInChatGPT(account: ChatGPTAccount, openBrowser: @escaping @MainActor @Sendable (URL) -> Bool,
                              callback: AsyncStream<String>?, timeout: Duration = .seconds(180)) async throws -> String {
        do {
            let status = try await account.signIn(openBrowser: openBrowser, pasted: callback, requirePlan: true, timeout: timeout)
            guard status.planAuthorized else {
                throw KestrelAccountError(.rejected, "ChatGPT plan usage wasn't authorized. Sign in again and allow plan usage.")
            }
            return label(status.email)
        } catch { throw describe(error) }
    }

    static func signOutChatGPT(account: ChatGPTAccount) async throws {
        do { _ = try await account.signOut() } catch { throw describe(error) }
    }

    static func googleCloudEmail(cli: GoogleCloudCLI) async throws -> String? {
        do { return try await cli.activeAccount() } catch { throw describe(error) }
    }

    static func signInGoogleCloud(cli: GoogleCloudCLI, openBrowser: @escaping @MainActor @Sendable (URL) -> Bool,
                                  timeout: Duration = .seconds(300)) async throws -> String {
        do {
            let account = try await cli.signIn(openBrowser: openBrowser, timeout: timeout)
            await GoogleAccount.shared.forgetToken()
            return account
        } catch { throw describe(error) }
    }

    static func signOutGoogleCloud(cli: GoogleCloudCLI) async throws {
        do {
            try await cli.signOut()
            await GoogleAccount.shared.forgetToken()
        } catch { throw describe(error) }
    }

    static func validateKey(_ key: String, provider: String, session: URLSession) async throws {
        guard ProviderRoute.trustedEndpoints[provider] != nil else {
            throw KestrelAccountError(.unsupportedProvider, "Keys for this provider can't be checked here.")
        }
        guard ProviderRoute.isUsableKey(key) else {
            throw KestrelAccountError(.invalidKey, "The key is empty or contains spaces or line breaks.")
        }
        do {
            let route = try ProviderRoute(name: provider, base: nil, key: key, environment: [:])
            try await route.validateKey(session: session)
        } catch { throw describe(error) }
    }

    private static func label(_ email: String?) -> String {
        guard let email, !email.isEmpty else { return "ChatGPT" }
        return email
    }

    /// Cancellation stays cancellation; everything else becomes a fixed message that names no secret.
    static func describe(_ error: Error) -> Error {
        if error is CancellationError || Task.isCancelled { return CancellationError() }
        switch error {
        case let error as KestrelAccountError: return error
        case let error as URLError:
            if error.code == .cancelled { return CancellationError() }
            return KestrelAccountError(.unavailable, "Could not reach the service. Check your connection and try again.")
        case let error as ProviderRoute.Invalid where error.status != nil:
            if error.status == 401 || error.status == 403 { return KestrelAccountError(.rejected, "The provider rejected this key.") }
            return KestrelAccountError(.unavailable, "The provider could not check this key (HTTP \(error.status ?? 0)).")
        case is ProviderError:
            return KestrelAccountError(.rejected, "ChatGPT sign-in has ended. Sign in again.")
        case let error as ChatGPTError: return KestrelAccountError(.failed, error.description)
        case let error as GoogleCloudCLI.Failure: return KestrelAccountError(.failed, error.description)
        case let error as ProviderRoute.Invalid: return KestrelAccountError(.unavailable, error.description)
        default: return KestrelAccountError(.failed, "The request could not be completed.")
        }
    }
}
#endif
