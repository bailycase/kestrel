#if os(macOS)
@testable import AgentCore
import Foundation
import Security
import Testing
@testable import KestrelRPC

// Offline and isolated: a private account directory per test, a fake HTTP layer, and a stand-in `gcloud`
// script. No test reads a real credential, opens a browser, or reaches a real server.
@Suite("Accounts", .serialized)
struct AccountsTests {
    @Suite("ChatGPT", .serialized) struct ChatGPT {
        @Test func signsInThroughTheLoopbackCallbackAndOut() async throws {
            let world = try World()
            defer { world.close() }
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == nil)
            let email = try await world.signIn()
            #expect(email == "person@example.test")
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == "person@example.test")
            try await KestrelAccounts.signOutChatGPT(account: world.account)
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == nil)
            #expect(world.requests.read().contains("revoke"))
        }

        @Test func anAuthorizedAccountWithoutAnEmailIsCalledChatGPT() async throws {
            let world = try World(email: nil)
            defer { world.close() }
            #expect(try await world.signIn() == "ChatGPT")
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == "ChatGPT")
        }

        @Test func aFailedOrDeniedSignInKeepsThePreviousCredential() async throws {
            let world = try World()
            defer { world.close() }
            _ = try await world.signIn()
            // The code is refused.
            world.mode.mutate { $0.tokenStatus = 400 }
            await #expect(throws: KestrelAccountError.self) { _ = try await world.signIn() }
            world.mode.mutate { $0.tokenStatus = 200 }
            // The identity belongs to another sign-in attempt.
            world.mode.mutate { $0.wrongNonce = true }
            await #expect(throws: KestrelAccountError.self) { _ = try await world.signIn() }
            world.mode.mutate { $0.wrongNonce = false }
            // Plan usage was not granted this time, which must not replace a plan grant.
            world.mode.mutate { $0.scope = "openid profile email offline_access" }
            await #expect(throws: KestrelAccountError.self) { _ = try await world.signIn() }
            world.mode.mutate { $0.scope = ChatGPTAccount.scope }
            // The user said no at the consent page.
            await #expect(throws: KestrelAccountError.self) { _ = try await world.signIn(denied: true) }
            // The browser could not be opened.
            await #expect(throws: KestrelAccountError.self) {
                _ = try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { _ in false }, callback: nil)
            }
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == "person@example.test")
        }

        @Test func aPlanlessFirstSignInIsAnErrorAndNotAuthorized() async throws {
            let world = try World()
            defer { world.close() }
            world.mode.mutate { $0.scope = "openid profile email offline_access" }
            await #expect(throws: KestrelAccountError.self) { _ = try await world.signIn() }
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == nil)
        }

        @Test func aPastedCallbackNeedsThisAttemptsState() async throws {
            let world = try World()
            defer { world.close() }
            let (pasted, feed) = AsyncStream<String>.makeStream()
            let opened = Locked<URL?>(nil)
            let task = Task {
                try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { url in
                    opened.mutate { $0 = url }
                    world.opened.mutate { $0 = url }
                    return true
                }, callback: pasted)
            }
            let url = try await eventually { opened.read() }
            let params = query(url)
            let state = try #require(params["state"])
            let port = try redirectPort(params)
            feed.yield("http://127.0.0.1:\(port)/auth/callback?code=bad&client_id=oaiapp_fixture&state=wrong")
            feed.yield("http://127.0.0.1:\(port + 1)/auth/callback?code=bad&client_id=oaiapp_fixture&state=\(state)")
            feed.yield("http://evil.example:\(port)/auth/callback?code=bad&client_id=oaiapp_fixture&state=\(state)")
            feed.yield("http://127.0.0.1:\(port)/other?code=bad&client_id=oaiapp_fixture&state=\(state)")
            feed.yield("not a url")
            feed.yield("  http://127.0.0.1:\(port)/auth/callback?code=pasted-code&client_id=oaiapp_fixture&state=\(state)\n")
            #expect(try await task.value == "person@example.test")
            feed.finish()
            #expect(world.codes.read() == ["pasted-code"])
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == "person@example.test")
        }

        @Test func aPastedDenialEndsSignInAndABarePasteWorks() async throws {
            let world = try World()
            defer { world.close() }
            for denied in [true, false] {
                let (pasted, feed) = AsyncStream<String>.makeStream()
                let opened = Locked<URL?>(nil)
                let task = Task {
                    try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { url in
                        opened.mutate { $0 = url }
                        world.opened.mutate { $0 = url }
                        return true
                    }, callback: pasted)
                }
                let sentURL = try await eventually { opened.read() }
                let state = try #require(query(sentURL)["state"])
                feed.yield(denied ? "error=access_denied&state=\(state)" : "code=bare-code&client_id=oaiapp_fixture&state=\(state)")
                if denied { await #expect(throws: KestrelAccountError.self) { _ = try await task.value } }
                else { #expect(try await task.value == "person@example.test") }
                feed.finish()
            }
        }

        @Test func aPasteWithTheWrongStateNeverReachesTheTokenEndpoint() async throws {
            let world = try World()
            defer { world.close() }
            let (pasted, feed) = AsyncStream<String>.makeStream()
            let opened = Locked<URL?>(nil)
            let task = Task {
                try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { url in
                    opened.mutate { $0 = url }
                    return true
                }, callback: pasted, timeout: .milliseconds(600))
            }
            let params = query(try await eventually { opened.read() })
            let port = try redirectPort(params)
            feed.yield("http://127.0.0.1:\(port)/auth/callback?code=stolen&client_id=oaiapp_fixture&state=attacker")
            await #expect(throws: KestrelAccountError.self) { _ = try await task.value }
            feed.finish()
            #expect(world.codes.read().isEmpty)
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == nil)
        }

        @Test func cancellingStopsTheListenerAndKeepsTheOldCredential() async throws {
            let world = try World()
            defer { world.close() }
            _ = try await world.signIn()
            let opened = Locked<URL?>(nil)
            let (pasted, feed) = AsyncStream<String>.makeStream()
            let task = Task {
                try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { url in
                    opened.mutate { $0 = url }
                    return true
                }, callback: pasted)
            }
            let url = try await eventually { opened.read() }
            let redirect = try #require(URL(string: try redirectString(query(url))))
            task.cancel()
            let started = ContinuousClock.now
            do {
                _ = try await task.value
                Issue.record("Cancelled sign-in finished")
            } catch { #expect(error is CancellationError) }
            #expect(ContinuousClock.now - started < .seconds(3))
            // The loopback port is released.
            var closed = false
            for _ in 0..<40 where !closed {
                do { _ = try await URLSession.shared.data(from: redirect) } catch { closed = true }
                if !closed { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(closed)
            feed.finish()
            #expect(try await KestrelAccounts.chatGPTEmail(account: world.account) == "person@example.test")
            #expect(world.codes.read().count == 1)
        }

        @Test func cancelledBeforeItStartsDoesNothing() async throws {
            let world = try World()
            defer { world.close() }
            let task = Task {
                await Task.yield()
                return try await KestrelAccounts.signInChatGPT(account: world.account, openBrowser: { _ in
                    Issue.record("A cancelled sign-in opened a browser")
                    return true
                }, callback: nil)
            }
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
        }
    }

    @Suite("Google Cloud", .serialized) struct GoogleCloud {
        @Test func signsInThroughTheHostBrowserAndOutWithoutATerminal() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            #expect(try await KestrelAccounts.googleCloudEmail(cli: gcloud.cli) == nil)
            let opened = Locked<[URL]>([])
            let email = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { url in
                opened.mutate { $0.append(url) }
                return true
            })
            #expect(email == "person@example.test")
            #expect(opened.read().map(\.host) == ["accounts.google.com"])
            #expect(try await KestrelAccounts.googleCloudEmail(cli: gcloud.cli) == "person@example.test")
            // gcloud used only the private configuration, did not open a browser itself, and had no terminal.
            #expect(gcloud.recorded("config") == gcloud.config.path)
            #expect(gcloud.recorded("browser") == "/usr/bin/true")
            #expect(gcloud.recorded("stdin") == "not a terminal")
            try await KestrelAccounts.signOutGoogleCloud(cli: gcloud.cli)
            #expect(try await KestrelAccounts.googleCloudEmail(cli: gcloud.cli) == nil)
        }

        @Test func aFailedSignInKeepsThePreviousAccount() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in true })
            gcloud.setMode("fail")
            await #expect(throws: KestrelAccountError.self) {
                _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in true })
            }
            #expect(try await KestrelAccounts.googleCloudEmail(cli: gcloud.cli) == "person@example.test")
        }

        @Test func onlyGoogleSignInAddressesAreOpenedAndAHostCanRefuseOne() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            gcloud.setMode("evil")
            await #expect(throws: KestrelAccountError.self) {
                _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in
                    Issue.record("opened a URL that is not Google's")
                    return true
                })
            }
            gcloud.setMode("hang")
            await #expect(throws: KestrelAccountError.self) {
                _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in false })
            }
            try await gcloud.expectChildGone()
        }

        @Test func cancellingEndsGcloud() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            gcloud.setMode("hang")
            let opened = Locked(false)
            let task = Task {
                try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in
                    opened.mutate { $0 = true }
                    return true
                })
            }
            _ = try await eventually { opened.read() ? true : nil }
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            try await gcloud.expectChildGone()
            #expect(try await KestrelAccounts.googleCloudEmail(cli: gcloud.cli) == nil)
        }

        @Test func aStuckGcloudTimesOutAndIsEnded() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            gcloud.setMode("hang")
            await #expect(throws: KestrelAccountError.self) {
                _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in true }, timeout: .milliseconds(700))
            }
            try await gcloud.expectChildGone()
        }

        @Test func aMissingCLIIsReportedWithoutAnythingRunning() async throws {
            let missing = GoogleCloudCLI(executable: URL(fileURLWithPath: "/nonexistent/gcloud"),
                                         configDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("unused-\(UUID().uuidString)"))
            do {
                _ = try await KestrelAccounts.googleCloudEmail(cli: missing)
                Issue.record("Expected an error")
            } catch let error as KestrelAccountError { #expect(error.kind == .unavailable) }
        }

        @Test func theAuthorizationURLMustBeGoogles() {
            #expect(GoogleCloudCLI.authorizationURL(in: "Your browser has been opened to visit:\n\n    https://accounts.google.com/o/oauth2/auth?a=1&b=2\n")?.host == "accounts.google.com")
            #expect(GoogleCloudCLI.authorizationURL(in: "https://accounts.google.com.evil.example/x") == nil)
            #expect(GoogleCloudCLI.authorizationURL(in: "http://accounts.google.com/x") == nil)
            #expect(GoogleCloudCLI.authorizationURL(in: "https://evil.example/?u=https://accounts.google.com/") == nil)
        }
    }

    @Suite("Keys", .serialized) struct Keys {
        @Test(arguments: [("deepseek", "api.deepseek.com", "/models"), ("kimi", "api.moonshot.ai", "/v1/models"),
                          ("openai-api", "api.openai.com", "/v1/models"), ("anthropic", "api.anthropic.com", "/v1/models")])
        func checksAKeyAgainstTheProvidersOwnCatalog(provider: String, host: String, path: String) async throws {
            let seen = Locked<[URLRequest]>([])
            let session = fixtureSession { request in
                seen.mutate { $0.append(request) }
                return (200, Data(#"{"data":[{"id":"m1"}],"has_more":false}"#.utf8))
            }
            defer { session.invalidateAndCancel() }
            try await KestrelAccounts.validateKey("fixture-key", provider: provider, session: session)
            let request = try #require(seen.read().first)
            #expect(request.url?.scheme == "https" && request.url?.host == host && request.url?.path == path)
            if provider == "anthropic" {
                #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture-key")
            } else {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            }
            #expect(seen.read().count == 1)
        }

        @Test func aRefusedKeyIsRejectedAndNeverQuoted() async throws {
            for status in [401, 403] {
                let session = fixtureSession { _ in (status, Data(#"{"error":"bad key fixture-secret-key"}"#.utf8)) }
                defer { session.invalidateAndCancel() }
                do {
                    try await KestrelAccounts.validateKey("fixture-secret-key", provider: "deepseek", session: session)
                    Issue.record("Expected a rejection")
                } catch let error as KestrelAccountError {
                    #expect(error.kind == .rejected)
                    #expect(!"\(error) \(error.localizedDescription) \(error.message)".contains("fixture-secret-key"))
                }
            }
        }

        @Test func aFailingProviderIsUnavailableNotRejected() async throws {
            let session = fixtureSession { _ in (503, Data()) }
            defer { session.invalidateAndCancel() }
            do {
                try await KestrelAccounts.validateKey("fixture-secret-key", provider: "kimi", session: session)
                Issue.record("Expected an error")
            } catch let error as KestrelAccountError { #expect(error.kind == .unavailable) }
            let offline = fixtureSession { _ in throw URLError(.notConnectedToInternet) }
            defer { offline.invalidateAndCancel() }
            do {
                try await KestrelAccounts.validateKey("fixture-secret-key", provider: "kimi", session: offline)
                Issue.record("Expected an error")
            } catch let error as KestrelAccountError {
                #expect(error.kind == .unavailable && !error.message.contains("fixture-secret-key"))
            }
        }

        @Test func unsupportedProvidersAndUnsendableKeysMakeNoRequest() async throws {
            let session = fixtureSession { _ in
                Issue.record("A request was made")
                return (200, Data())
            }
            defer { session.invalidateAndCancel() }
            for (key, provider, kind) in [("k", "partner", KestrelAccountError.Kind.unsupportedProvider),
                                          ("k", "openai", .unsupportedProvider), ("k", "gemini", .unsupportedProvider),
                                          ("", "kimi", .invalidKey), ("two words", "kimi", .invalidKey),
                                          ("key\nHeader: x", "kimi", .invalidKey)] {
                do {
                    try await KestrelAccounts.validateKey(key, provider: provider, session: session)
                    Issue.record("Expected an error")
                } catch let error as KestrelAccountError { #expect(error.kind == kind) }
            }
        }
    }

    @Suite("Host keys and model lists", .serialized) struct HostKeys {
        @Test func goChecksUsageButNeverSendsTheKeyToThePublicList() async throws {
            let session = fixtureSession { request in
                #expect(request.url?.host == "opencode.ai")
                switch request.url?.path {
                case "/inference/go/v1/usage":
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
                    return (200, Data(#"{"usage":{"rolling":{}}}"#.utf8))
                case "/inference/go/v1/models":
                    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                    return (200, Data(#"{"data":[{"id":"go-chat","type":"chat"},{"id":"embed","type":"embedding"}]}"#.utf8))
                default: return (404, Data())
                }
            }
            defer { session.invalidateAndCancel() }
            try await KestrelAccounts.validateKey("fixture", provider: "opencode-go", session: session)
            let keys = ["opencode-go": "fixture"]
            let models = await KestrelServer.keyedModels(apiKeys: keys, session: session)
            #expect(models.compactMap { $0["id"] as? String } == ["go-chat"])
            let launch = Launch.parse(["--provider","opencode-go","--model","go-chat"], apiKeys: keys)
            #expect(launch.apiKey == "fixture")
            let refused = fixtureSession { _ in (401, Data()) }
            defer { refused.invalidateAndCancel() }
            await #expect(throws: KestrelAccountError.self) {
                try await KestrelAccounts.validateKey("fixture", provider: "opencode-go", session: refused)
            }
        }

        @Test func aHostKeyServesOnlyItsProvidersFixedEndpoint() {
            let keys = ["kimi": "kimi-key", "deepseek": "deepseek-key", "anthropic": "anthropic-key", "openai-api": "openai-key"]
            let kimi = Launch.parse(["--provider", "kimi", "--model", "m"], apiKeys: keys)
            #expect(kimi.apiKey == "kimi-key" && kimi.baseURL.host == "api.moonshot.ai" && kimi.providerID == "kimi")
            #expect(Launch.parse(["--provider", "openai-api", "--model", "m"], apiKeys: keys).apiKey == "openai-key")
            let anthropic = Launch.parse(["--provider", "anthropic", "--model", "m"], apiKeys: keys)
            #expect(anthropic.apiKey == "anthropic-key" && !anthropic.useAnthropicHelper)
            // Another endpoint, a base URL of the launch's own, or a key it names keeps the host's key out.
            #expect(Launch.parse(["--provider", "partner", "--base-url", "https://example.org/v1", "--model", "m"],
                                 apiKeys: ["partner": "partner-key", "kimi": "kimi-key"]).apiKey != "partner-key")
            #expect(Launch.parse(["--provider", "kimi", "--base-url", "https://example.org/v1", "--model", "m"], apiKeys: keys).apiKey != "kimi-key")
            #expect(Launch.parse(["--provider", "kimi", "--api-key", "own", "--model", "m"], apiKeys: keys).apiKey == "own")
            // Unusable keys are ignored rather than sent.
            #expect(Launch.parse(["--provider", "kimi", "--model", "m"], apiKeys: ["kimi": "a b"]).apiKey != "a b")
            #expect(Launch.parse(["--provider", "kimi", "--model", "m"], apiKeys: ["deepseek": "deepseek-key"]).apiKey != "deepseek-key")
        }

        @Test func keyedProvidersListTheirLiveModelsAndPartialFailuresAreDropped() async throws {
            let seen = Locked<[String]>([])
            let session = fixtureSession { request in
                let host = request.url?.host ?? ""
                seen.mutate { $0.append(host) }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key-for-\(host)" ||
                        request.value(forHTTPHeaderField: "x-api-key") == "key-for-\(host)")
                switch host {
                case "api.anthropic.com": return (200, Data(#"{"data":[{"id":"claude-a"},{"id":"claude-a"}],"has_more":false}"#.utf8))
                case "api.openai.com": return (200, Data(#"{"data":[{"id":"gpt-a"},{"id":"gpt-b"}]}"#.utf8))
                case "api.moonshot.ai": return (500, Data())
                case "api.deepseek.com": return (200, Data(#"{"data":[{"id":"deepseek-flash"},{"id":"deepseek-other"}]}"#.utf8))
                default: return (404, Data())
                }
            }
            defer { session.invalidateAndCancel() }
            let keys = ["anthropic": "key-for-api.anthropic.com", "openai-api": "key-for-api.openai.com",
                        "kimi": "key-for-api.moonshot.ai", "deepseek": "key-for-api.deepseek.com",
                        "partner": "never-sent", "openai": "never-sent", "gemini": "never-sent"]
            let list = KestrelServer.uniqueModels(await KestrelServer.keyedModels(apiKeys: keys, session: session))
            #expect(list.map { "\($0["provider"] as! String)/\($0["id"] as! String)" } ==
                    ["anthropic/claude-a", "openai-api/gpt-a", "openai-api/gpt-b", "deepseek/deepseek-flash", "deepseek/deepseek-other"])
            let flash = try #require(list.first { $0["id"] as? String == "deepseek-flash" })
            #expect(flash["reasoning"] as? Bool == true && flash["contextWindow"] as? Int == 1_048_576)
            #expect(Set(seen.read()) == ["api.anthropic.com", "api.openai.com", "api.moonshot.ai", "api.deepseek.com"])
            let none = await KestrelServer.keyedModels(apiKeys: ["kimi": "bad key"], session: session)
            #expect(none.isEmpty)
        }

        @Test func aSignedInOrHelperModelOutranksTheSameKeyedModel() {
            let merged = KestrelServer.uniqueModels([["provider": "anthropic", "id": "m", "name": "From sign-in"],
                                                     ["provider": "anthropic", "id": "m", "name": "From key"],
                                                     ["provider": "kimi", "id": "m", "name": "Other provider"]])
            #expect(merged.map { $0["name"] as! String } == ["From sign-in", "Other provider"])
        }

        @Test func geminiModelsNeedAProjectASignedInAccountAndAReadableCatalog() async throws {
            let gcloud = try FakeGcloud()
            defer { gcloud.close() }
            let requests = Locked<[URLRequest]>([])
            let session = fixtureSession { request in
                requests.mutate { $0.append(request) }
                let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "pageToken" }?.value
                if token == nil {
                    return (200, Data(#"{"publisherModels":[{"name":"publishers/google/models/gemini-fixture-pro"},{"name":"publishers/google/models/text-bison"}],"nextPageToken":"p2"}"#.utf8))
                }
                return (200, Data(#"{"publisherModels":[{"name":"publishers/google/models/gemini-fixture-pro"},{"name":"publishers/google/models/gemini-fixture-flash"}]}"#.utf8))
            }
            defer { session.invalidateAndCancel() }
            let catalog = URL(string: "https://catalog.fixture.test/models")!
            let environment = ["GOOGLE_CLOUD_PROJECT": "fixture-project"]
            let token: @Sendable () async throws -> String = { "fixture-token" }
            // Not signed in: nothing, and no request.
            #expect(await KestrelServer.geminiModels(environment: environment, cli: gcloud.cli, session: session, catalog: catalog, token: token).isEmpty)
            _ = try await KestrelAccounts.signInGoogleCloud(cli: gcloud.cli, openBrowser: { _ in true })
            #expect(await KestrelServer.geminiModels(environment: [:], cli: gcloud.cli, session: session, catalog: catalog, token: token).isEmpty)
            #expect(requests.read().isEmpty)
            let models = await KestrelServer.geminiModels(environment: environment, cli: gcloud.cli, session: session, catalog: catalog, token: token)
            #expect(models.map { $0["id"] as! String } == ["google/gemini-fixture-pro", "google/gemini-fixture-flash"])
            #expect(models.allSatisfy { $0["provider"] as? String == "gemini" })
            #expect(requests.read().allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token" })
            let failing = fixtureSession { _ in (403, Data()) }
            defer { failing.invalidateAndCancel() }
            #expect(await KestrelServer.geminiModels(environment: environment, cli: gcloud.cli, session: failing, catalog: catalog, token: token).isEmpty)
        }
    }
}

// MARK: - ChatGPT fixtures

private struct Mode: Sendable {
    var tokenStatus = 200
    var scope = ChatGPTAccount.scope
    var wrongNonce = false
}

private final class World: @unchecked Sendable {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-accounts-\(UUID().uuidString)")
    let mode = Locked(Mode())
    let requests = Locked<[String]>([])
    let codes = Locked<[String]>([])
    let opened = Locked<URL?>(nil)
    let signer: IdentityFixture
    var session: URLSession!
    var account: ChatGPTAccount!

    init(email: String? = "person@example.test") throws {
        signer = try IdentityFixture(email: email)
        session = fixtureSession { [self] request in
            switch request.url?.path {
            case "/api/accounts/oauth/token":
                requests.mutate { $0.append("token") }
                let fields = try formData(request)
                let current = mode.read()
                if current.tokenStatus != 200 { return (current.tokenStatus, Data("{}".utf8)) }
                if fields["grant_type"] == "authorization_code" { codes.mutate { $0.append(fields["code"] ?? "") } }
                guard let url = opened.read() else { throw URLError(.badServerResponse) }
                let nonce = current.wrongNonce ? "someone-elses-nonce" : (query(url)["nonce"] ?? "")
                return try (200, JSONSerialization.data(withJSONObject: [
                    "access_token": "fixture-access", "refresh_token": "fixture-refresh", "id_token": try signer.token(nonce: nonce),
                    "token_type": "Bearer", "scope": current.scope, "expires_in": 3600] as [String: Any]))
            case "/.well-known/jwks.json":
                return (200, signer.jwks)
            case "/api/accounts/oauth/revoke":
                requests.mutate { $0.append("revoke") }
                return (200, Data())
            default: throw URLError(.unsupportedURL)
            }
        }
        account = ChatGPTAccount(directory: directory, session: session)
    }

    func close() {
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Signs in as a browser would: by visiting the loopback redirect the sign-in page names.
    func signIn(denied: Bool = false) async throws -> String {
        try await KestrelAccounts.signInChatGPT(account: account, openBrowser: { [self] url in
            opened.mutate { $0 = url }
            let params = query(url)
            Task {
                guard let redirect = params["redirect_uri"], var parts = URLComponents(string: redirect) else { return }
                let state = params["state"] ?? ""
                parts.percentEncodedQuery = denied ? "error=access_denied&state=\(state)" : "code=fixture-code&client_id=oaiapp_fixture&state=\(state)"
                _ = try? await URLSession.shared.data(from: parts.url!)
            }
            return true
        }, callback: nil)
    }
}

// MARK: - Google fixtures

/// A stand-in for gcloud that keeps its state under the configuration directory it is given.
private final class FakeGcloud: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-gcloud-fixture-\(UUID().uuidString)")
    var config: URL { root.appendingPathComponent("config") }
    let cli: GoogleCloudCLI

    init() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("config"), withIntermediateDirectories: true)
        let script = root.appendingPathComponent("gcloud")
        try """
        #!/bin/sh
        # fake gcloud: $1 is "auth"
        c="$CLOUDSDK_CONFIG"
        mode=$(cat "$c/mode" 2>/dev/null || echo ok)
        case "$2" in
        list) [ -f "$c/account" ] && cat "$c/account"; exit 0 ;;
        revoke) rm -f "$c/account"; exit 0 ;;
        login)
          echo "$c" > "$c/config"
          echo $$ > "$c/pid"
          echo "$BROWSER" > "$c/browser"
          if [ -t 0 ]; then echo "a terminal" > "$c/stdin"; else echo "not a terminal" > "$c/stdin"; fi
          case "$mode" in
          evil) echo "Your browser has been opened to visit: https://evil.example/o/oauth2/auth?x=1" >&2; exit 0 ;;
          *) echo "Your browser has been opened to visit:" >&2; echo "" >&2
             echo "    https://accounts.google.com/o/oauth2/auth?client_id=fixture&state=s" >&2 ;;
          esac
          sleep 0.5
          case "$mode" in
          fail) exit 1 ;;
          hang) exec sleep 60 ;;
          *) echo "person@example.test" > "$c/account"; exit 0 ;;
          esac ;;
        esac
        exit 2
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        cli = GoogleCloudCLI(executable: script, configDirectory: root.appendingPathComponent("config"))
    }

    func close() {
        if let pid = pid { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: root)
    }

    func setMode(_ mode: String) { try? mode.write(to: config.appendingPathComponent("mode"), atomically: true, encoding: .utf8) }

    func recorded(_ name: String) -> String? {
        (try? String(contentsOf: config.appendingPathComponent(name), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var pid: pid_t? { recorded("pid").flatMap { pid_t($0) } }

    func expectChildGone() async throws {
        guard let pid else { Issue.record("gcloud never started"); return }
        for _ in 0..<60 {
            if kill(pid, 0) != 0 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("gcloud was left running")
    }
}

// MARK: - Shared helpers

private func redirectString(_ params: [String: String]) throws -> String {
    try #require(params["redirect_uri"])
}

private func redirectPort(_ params: [String: String]) throws -> Int {
    try #require(URLComponents(string: try redirectString(params))?.port)
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult func mutate<T>(_ body: (inout Value) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

private func eventually<T>(_ produce: () -> T?) async throws -> T {
    for _ in 0..<200 {
        if let value = produce() { return value }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw URLError(.timedOut)
}

private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> (Int, Data))?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler.read() else { throw URLError(.badServerResponse) }
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func fixtureSession(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) -> URLSession {
    FixtureProtocol.handler.mutate { $0 = handler }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FixtureProtocol.self]
    return URLSession(configuration: config)
}

private func query(_ url: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
        .compactMap { item in item.value.map { (item.name, $0) } })
}

private func formData(_ request: URLRequest) throws -> [String: String] {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 2048)
        while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer.prefix(n)) }
    }
    return query(try #require(URL(string: "https://fixture.test/?" + String(decoding: body, as: UTF8.self))))
}

private struct IdentityFixture: @unchecked Sendable {
    let privateKey: SecKey
    let email: String?
    let jwks: Data

    init(email: String?) throws {
        self.email = email
        privateKey = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(privateKey))
        let der = try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        let key = ["kid": "fixture-key", "alg": "RS256", "use": "sig", "kty": "RSA",
                   "n": base64URL(der.subdata(in: 9..<265)), "e": "AQAB"]
        jwks = try JSONSerialization.data(withJSONObject: ["keys": [key]])
    }

    func token(nonce: String) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["kid": "fixture-key", "alg": "RS256"])
        var claims: [String: Any] = ["iss": "https://auth.openai.com", "aud": "oaiapp_fixture",
                                     "exp": Int(Date().timeIntervalSince1970) + 1800, "nonce": nonce, "sub": "fixture-subject"]
        if let email { claims["email"] = email }
        let input = base64URL(header) + "." + base64URL(try JSONSerialization.data(withJSONObject: claims))
        let sig = try #require(SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil))
        return input + "." + base64URL(sig as Data)
    }
}

private func base64URL(_ bytes: Data) -> String {
    bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
#endif
