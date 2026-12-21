import AgentCore
import AgentTools
import Foundation
import Testing

/// A read-only session's tools (`--read-only`) read and search, and nothing else.
@Suite("Read-only tools")
struct ReadOnlyToolsTests {
    @Test func itsToolsOnlyReadAndSearch() {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory)
        #expect(DefaultTools.readOnly(workspace: workspace).map(\.name) == ["read", "search"])
        #expect(DefaultTools.readOnly(workspace: workspace, outputStore: ToolOutputStore.standard).map(\.name) == ["read", "search", "read_output"])
        #expect(!DefaultTools.readOnlySystemPrompt.isEmpty)
    }
}
