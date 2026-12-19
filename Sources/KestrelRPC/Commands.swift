import AgentCore
import Foundation

/// The slash commands a session takes: its skills (`/skill:<name>`) and its prompt templates (`/<name>`), which are
/// Markdown files in the `--prompts` folders. `get_commands` lists them, and a prompt that starts with one is
/// replaced by what it stands for before the model sees it.
public struct Commands: Sendable {
    public struct Template: Sendable, Equatable {
        public var name: String
        public var description: String
        public var argumentHint: String?
        public var url: URL
    }

    public var skills: [Skill]
    public var templates: [Template]

    public init(skills: [Skill] = [], templates: [Template] = []) {
        self.skills = skills
        self.templates = templates
    }

    /// The `*.md` files directly in each folder, by name. The first of a name wins, so an earlier folder overrides.
    public static func templates(in directories: [URL]) -> [Template] {
        var found: [String: Template] = [:]
        for directory in directories {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for file in files where file.pathExtension.lowercased() == "md" {
                let name = file.deletingPathExtension().lastPathComponent
                guard found[name] == nil, !name.isEmpty, !name.contains(where: \.isWhitespace),
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let fields = frontmatter(text)
                let first = SkillCatalog.body(of: text).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                found[name] = Template(name: name, description: fields["description"] ?? String(first.prefix(160)),
                                       argumentHint: fields["argument-hint"], url: file)
            }
        }
        return found.values.sorted { $0.name < $1.name }
    }

    /// What `get_commands` answers: one object per command, in the shape hosts already read.
    public var listing: [[String: Any]] {
        templates.map { template in
            var item: [String: Any] = ["name": template.name, "description": template.description, "source": "prompt",
                                       "sourceInfo": ["path": template.url.path]]
            if let hint = template.argumentHint { item["argumentHint"] = hint }
            return item
        } + skills.map { skill in
            ["name": "skill:\(skill.name)", "description": skill.description, "source": "skill", "sourceInfo": ["path": skill.url.path]]
        }
    }

    /// `message` with a leading command replaced by what it stands for, or as it is when it names none.
    public func expand(_ message: String) -> String {
        guard message.hasPrefix("/") else { return message }
        let head = message.dropFirst().prefix { !$0.isWhitespace }
        let rest = message.dropFirst(head.count + 1).trimmingCharacters(in: .whitespacesAndNewlines)
        if head.hasPrefix("skill:"), let skill = skills.first(where: { $0.name == head.dropFirst("skill:".count) }),
           let body = try? SkillCatalog.load(skill) {
            // Relative paths in a skill are beside its file.
            let block = "<skill name=\"\(skill.name)\" location=\"\(skill.url.path)\">\nReferences are relative to \(skill.url.deletingLastPathComponent().path).\n\n\(body)\n</skill>"
            return rest.isEmpty ? block : block + "\n\n" + rest
        }
        if let template = templates.first(where: { $0.name == head }), let text = try? String(contentsOf: template.url, encoding: .utf8) {
            return Self.substitute(SkillCatalog.body(of: text), arguments: Self.words(rest), all: rest)
        }
        return message
    }

    /// `$1`…`$9` are the arguments by position, and `$@` and `$ARGUMENTS` are all of them; one never given is empty.
    static func substitute(_ body: String, arguments: [String], all: String) -> String {
        var result = ""
        var index = body.startIndex
        while index < body.endIndex {
            guard body[index] == "$" else { result.append(body[index]); index = body.index(after: index); continue }
            let after = body.index(after: index)
            if body[after...].hasPrefix("ARGUMENTS") {
                result += all
                index = body.index(after, offsetBy: "ARGUMENTS".count)
            } else if after < body.endIndex, body[after] == "@" {
                result += all
                index = body.index(after: after)
            } else if after < body.endIndex, let digit = body[after].wholeNumberValue, digit > 0, body[after].isASCII {
                result += digit <= arguments.count ? arguments[digit - 1] : ""
                index = body.index(after: after)
            } else {
                result.append("$")
                index = after
            }
        }
        return result
    }

    /// Arguments as a shell would split them: on spaces, with quotes keeping a phrase whole.
    static func words(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var open = false
        for character in text {
            if let q = quote {
                if character == q { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                open = true
            } else if character.isWhitespace {
                if open || !current.isEmpty { words.append(current) }
                current = ""
                open = false
            } else {
                current.append(character)
            }
        }
        if open || !current.isEmpty { words.append(current) }
        return words
    }

    private static func frontmatter(_ text: String) -> [String: String] {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else { return [:] }
        var fields: [String: String] = [:]
        for line in lines[1..<end] {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            var value = parts[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            if !value.isEmpty { fields[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] = value }
        }
        return fields
    }
}
