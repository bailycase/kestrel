import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

/// `--read-only`: a host's side question reads and searches the folder and changes nothing.
@Suite("Read-only launch")
struct ReadOnlyLaunchTests {
    @Test func aReadOnlyLaunchKeepsNoSubagentsOrServers() {
        let launch = Launch.parse(["--provider", "kimi", "--model", "m", "--read-only", "--subagents", "--mcp", "server --flag"])
        #expect(launch.readOnly)
        #expect(!launch.subagents)
        #expect(launch.mcpCommands.isEmpty)
        #expect(!Launch.parse(["--provider", "kimi", "--model", "m"]).readOnly)
    }
}
