import Foundation
import Testing
@testable import AgentCore

/// `setBeforeRun`: what a host must have in place before a run reads its tools (MCP servers still connecting).
@Suite("Before a run")
struct BeforeRunTests {
    @Test func toolsAddedWhileARunWaitsAreOfferedToItsFirstRequest() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "ok"))])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        thread.setBeforeRun { [weak thread] in
            try? await Task.sleep(for: .milliseconds(50))
            thread?.addTools([EchoTool(name: "mcp__notes__lookup")])
        }
        for await _ in thread.send("look it up") {}
        #expect(provider.requests.first?.tools.map(\.name) == ["mcp__notes__lookup"])
    }
}
