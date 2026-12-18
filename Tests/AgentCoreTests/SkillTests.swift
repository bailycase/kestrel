import Foundation
import Testing
@testable import AgentCore
@testable import AgentTools

private func makeSkillsTree() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("skills-\(UUID().uuidString)", isDirectory: true)
    let alpha = root.appendingPathComponent("release-notes", isDirectory: true)
    let beta = root.appendingPathComponent("plain", isDirectory: true)
    let ignored = root.appendingPathComponent("not-a-skill", isDirectory: true)
    for directory in [alpha, beta, ignored] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try """
    ---
    name: release-notes
    description: Writes release notes from a git log
    ---

    # Release notes

    Read the log, group by type, write short entries.
    """.write(to: alpha.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try """
    # Plain skill

    Do the plain thing carefully.
    """.write(to: beta.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
    try "nothing here".write(to: ignored.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
    return root
}

struct SkillCatalogTests {
    @Test func discoversSkillsAndReadsTheirFrontmatter() throws {
        let root = try makeSkillsTree()
        let skills = SkillCatalog.discover(in: [root])

        #expect(skills.map(\.name) == ["plain", "release-notes"])
        let release = skills.first { $0.name == "release-notes" }
        #expect(release?.description == "Writes release notes from a git log")

        // No frontmatter: the folder names it and the first real line describes it.
        let plain = skills.first { $0.name == "plain" }
        #expect(plain?.description == "Do the plain thing carefully.")
    }

    @Test func loadingReturnsTheBodyWithoutFrontmatter() throws {
        let root = try makeSkillsTree()
        let skill = try #require(SkillCatalog.discover(in: [root]).first { $0.name == "release-notes" })
        let body = try SkillCatalog.load(skill)

        #expect(!body.contains("description:"))
        #expect(body.hasPrefix("# Release notes"))
        #expect(body.contains("group by type"))
    }

    @Test func thePromptSectionListsNamesAndDescriptions() throws {
        let root = try makeSkillsTree()
        let section = SkillCatalog.promptSection(SkillCatalog.discover(in: [root]))

        #expect(section.contains("skill tool"))
        #expect(section.contains("- release-notes: Writes release notes from a git log"))
        #expect(SkillCatalog.promptSection([]).isEmpty)
    }

    @Test func theFirstSchemaOfANameWins() throws {
        let first = try makeSkillsTree()
        let second = FileManager.default.temporaryDirectory
            .appendingPathComponent("skills-second-\(UUID().uuidString)", isDirectory: true)
        let duplicate = second.appendingPathComponent("release-notes", isDirectory: true)
        try FileManager.default.createDirectory(at: duplicate, withIntermediateDirectories: true)
        try "---\nname: release-notes\ndescription: The other one\n---\nbody"
            .write(to: duplicate.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let skills = SkillCatalog.discover(in: [first, second])
        #expect(skills.filter { $0.name == "release-notes" }.count == 1)
        #expect(skills.first { $0.name == "release-notes" }?.description == "Writes release notes from a git log")
    }
}

struct SkillToolTests {
    @Test func loadsTheBodyByItsName() async throws {
        let root = try makeSkillsTree()
        let tool = SkillTool(skills: SkillCatalog.discover(in: [root]))

        let output = try await tool.call(arguments: ["name": .string("plain")])
        #expect(output.isError == false)
        #expect(output.content.contains("Do the plain thing carefully."))
    }

    @Test func anUnknownNameListsWhatExists() async throws {
        let root = try makeSkillsTree()
        let tool = SkillTool(skills: SkillCatalog.discover(in: [root]))

        let output = try await tool.call(arguments: ["name": .string("nope")])
        #expect(output.isError)
        #expect(output.content.contains("plain"))
        #expect(output.content.contains("release-notes"))
    }

    @Test func aMissingNameIsAnArgumentError() async {
        let tool = SkillTool(skills: [])
        await #expect(throws: ToolError.self) {
            _ = try await tool.call(arguments: .object([:]))
        }
    }
}
