#if os(macOS)
import AgentCore
import Foundation
import KestrelRPC
import Testing

struct CredentialProfileTests {
    @Test func installedAccountsNeverAliasStandaloneOrOtherInstallations() {
        let home = URL(fileURLWithPath: "/sample")
        let cli = CredentialProfile(home: home, application: nil)
        let app = CredentialProfile(home: home, application: "com.example.host")
        let dev = CredentialProfile(home: home, application: "com.example.host.dev")
        #expect(cli.root.path == "/sample/Library/Application Support/Kestrel")
        #expect(app.service == "com.example.host.kestrel")
        #expect(Set([cli, app, dev].map(\.service)).count == 3)
        for provider in ["OpenAI", "GoogleCloud"] {
            #expect(Set([cli, app, dev].map { $0.root.appendingPathComponent(provider).path }).count == 3)
        }
    }

    @Test func launchNeverReadsAnUnrelatedOrOverriddenKey() {
        var reads: [String] = []
        func fetch(_ arguments: [String]) -> [String: String] {
            KestrelAccounts.launchKeys(arguments: arguments) { id in reads.append(id); return "test-only" }
        }
        for flags in [["--base-url", "https://example.invalid"], ["--api-key", "explicit"]] {
            #expect(fetch(["--provider", "deepseek"] + flags).isEmpty)
        }
        #expect(fetch(["--provider", "openai"]).isEmpty)
        #expect(fetch(["--provider", "unknown"]).isEmpty)
        #expect(reads.isEmpty)
        #expect(fetch(["--provider", "opencode-go"]) == ["opencode-go": "test-only"])
        #expect(reads == ["opencode-go"])
    }
}
#endif
