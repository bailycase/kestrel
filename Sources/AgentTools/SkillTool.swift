import Foundation
import AgentCore

/// Loads a skill's instructions into the conversation by name. The prompt only
/// lists names and descriptions; this is how a skill's body arrives.
public struct SkillTool: Tool {
    public let name = "skill"

    public var description: String {
        "Load a skill's instructions by name. Use it when a skill in the prompt "
            + "matches the task you are about to do."
    }

    public let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "name": .object([
                "type": .string("string"),
                "description": .string("The skill's name, exactly as listed in the prompt."),
            ]),
        ]),
        "required": .array([.string("name")]),
    ])

    public var isMutating: Bool { false }

    private let skills: [Skill]

    public init(skills: [Skill]) {
        self.skills = skills
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let requested = arguments["name"]?.stringValue, !requested.isEmpty else {
            throw ToolError.invalidArguments("name is required")
        }
        guard let skill = skills.first(where: { $0.name == requested }) else {
            let available = skills.map(\.name).joined(separator: ", ")
            return .error("Error: no skill named \(requested). Available skills: \(available)")
        }
        do {
            return .text(try SkillCatalog.load(skill))
        } catch {
            return .error("Error: could not read \(skill.url.lastPathComponent): \(error)")
        }
    }
}
