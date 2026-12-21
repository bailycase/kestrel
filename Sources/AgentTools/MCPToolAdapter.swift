#if os(macOS) || os(Linux)

import Foundation
import AgentCore

/// Exposes one tool from an MCP server as a harness tool. Arguments pass
/// through untouched; the server's text content comes back as the result.
public struct MCPToolAdapter: Tool {
    public let name: String
    public let description: String
    public let parameters: JSONValue

    /// An MCP tool can change anything the server can, so it is mutating.
    public var isMutating: Bool { true }

    private let client: any MCPToolCalling
    private let remoteName: String
    /// Set when the host doesn't let this tool run here: what the model is told instead.
    private let refusal: String?

    public init(client: any MCPToolCalling, tool: MCPTool, name: String? = nil, refusal: String? = nil) {
        self.client = client
        self.remoteName = tool.name
        self.refusal = refusal
        self.name = name ?? tool.name
        self.description = tool.description.isEmpty
            ? "An MCP tool named \(tool.name)."
            : tool.description
        self.parameters = tool.inputSchema
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        if let refusal { return .error(refusal) }
        do {
            let result = try await client.call(name: remoteName, arguments: arguments)
            return ToolOutput(content: result.text, images: result.images)
        } catch MCPError.serverError(let code, let message) where code == MCPClient.toolErrorCode {
            // The tool ran and said it failed: the model reads what it said, as it reads any tool's error.
            return .error(message)
        } catch MCPError.signInRequired(let message) {
            // The server needs its host to sign in again: the model reads what to do, as pi's thread reads it.
            return .error(message)
        } catch {
            return .error("Error: MCP tool \(remoteName) failed: \(error)")
        }
    }
}

#endif
