import Foundation

/// A reusable procedure stored as `<directory>/<name>/SKILL.md`. The body is
/// loaded on demand by the `skill` tool, so only the name and description ride
/// in the prompt.
public struct Skill: Sendable, Equatable {
    public let name: String
    public let description: String
    public let url: URL

    public init(name: String, description: String, url: URL) {
        self.name = name
        self.description = description
        self.url = url
    }
}

public enum SkillCatalog {
    /// Reads each directory's immediate subdirectories for a `SKILL.md`, in
    /// name order. The first skill of a given name wins, so an explicit
    /// directory can be layered over a shared one.
    public static func discover(in directories: [URL]) -> [Skill] {
        var found: [String: Skill] = [:]
        for directory in directories {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in contents {
                let manifest = entry.appendingPathComponent("SKILL.md")
                guard FileManager.default.fileExists(atPath: manifest.path),
                      let text = try? String(contentsOf: manifest, encoding: .utf8)
                else { continue }
                let parsed = parse(text, fallbackName: entry.lastPathComponent)
                if found[parsed.name] == nil {
                    found[parsed.name] = Skill(
                        name: parsed.name,
                        description: parsed.description,
                        url: manifest
                    )
                }
            }
        }
        return found.values.sorted { $0.name < $1.name }
    }

    /// The skill's instructions, without its frontmatter.
    public static func load(_ skill: Skill) throws -> String {
        let text = try String(contentsOf: skill.url, encoding: .utf8)
        return body(of: text)
    }

    /// The prompt section that lists what can be loaded, or an empty string
    /// when there are no skills.
    public static func promptSection(_ skills: [Skill]) -> String {
        guard !skills.isEmpty else { return "" }
        var lines = [
            "Skills are procedures you can load by name with the skill tool. Load one when its description matches the task.",
            "",
        ]
        for skill in skills {
            lines.append("- \(skill.name): \(skill.description)")
        }
        return lines.joined(separator: "\n")
    }

    static func parse(_ text: String, fallbackName: String) -> (name: String, description: String) {
        let all = text.components(separatedBy: .newlines)
        var name = fallbackName
        var description = ""

        if let first = all.first, first.trimmingCharacters(in: .whitespaces) == "---",
           let end = all.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            for line in all[1..<end] {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                var value = parts[1].trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                switch key {
                case "name": name = value.isEmpty ? fallbackName : value
                case "description": description = value
                default: break
                }
            }
        }

        if description.isEmpty {
            description = body(of: text)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? "A skill with no description."
            if description.count > 160 {
                description = String(description.prefix(157)) + "..."
            }
        }
        return (name, description)
    }

    public static func body(of text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" })
        else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
