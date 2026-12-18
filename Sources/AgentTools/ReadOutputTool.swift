import Foundation
import AgentCore

/// Reads part of a tool result that was too large for the context. The id comes
/// from the note the loop appends when it spills the full text.
public struct ReadOutputTool: Tool {
    public let name = "read_output"
    public var description: String {
        "Read part of a tool result that was too large for the context. Pass the call_id from the truncation note."
    }
    public var isMutating: Bool { false }
    public let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "call_id": .object(["type": .string("string"), "description": .string("id from the truncation note")]),
            "offset": .object(["type": .string("integer"), "description": .string("first line, starting at 1")]),
            "limit": .object(["type": .string("integer"), "description": .string("how many lines, default 400")])
        ]),
        "required": .array([.string("call_id")])
    ])

    private let store: ToolOutputStore

    public init(store: ToolOutputStore) {
        self.store = store
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let id = arguments["call_id"]?.stringValue, !id.isEmpty else {
            throw ToolError.invalidArguments("call_id is required")
        }
        let offset = max(1, arguments["offset"]?.intValue ?? 1) - 1
        let limit = arguments["limit"]?.intValue ?? 400
        guard let page = store.read(id: id, offset: offset, limit: limit) else {
            return .error("Error: no stored output for call_id \(id)")
        }
        return .text("[lines \(page.firstLine)-\(page.lastLine) of \(page.totalLines)]\n" + page.text)
    }
}
