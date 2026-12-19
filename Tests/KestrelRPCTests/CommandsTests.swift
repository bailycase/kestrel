import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

@Suite("Slash commands")
struct CommandsTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-commands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aTemplateTakesItsArgumentsByPositionAndWhole() throws {
        let prompts = try folder()
        defer { try? FileManager.default.removeItem(at: prompts) }
        try "---\ndescription: Review a change\nargument-hint: <branch> [focus]\n---\nReview $1 for $2. All: $@ / $ARGUMENTS. Cost: $5 and $.\n"
            .write(to: prompts.appendingPathComponent("review.md"), atomically: true, encoding: .utf8)
        let commands = Commands(templates: Commands.templates(in: [prompts]))
        #expect(commands.templates.map(\.name) == ["review"])
        #expect(commands.templates.first?.argumentHint == "<branch> [focus]")
        #expect(commands.expand(#"/review main "error paths""#) == "Review main for error paths. All: main \"error paths\" / main \"error paths\". Cost:  and $.")
        let listed = try #require(commands.listing.first)
        #expect(listed["name"] as? String == "review")
        #expect(listed["source"] as? String == "prompt")
        #expect(listed["argumentHint"] as? String == "<branch> [focus]")
        #expect((listed["sourceInfo"] as? [String: String])?["path"]?.hasSuffix("/" + prompts.lastPathComponent + "/review.md") == true)
    }

    @Test func aSkillCommandBringsItsInstructionsAndWhatWasAsked() throws {
        let skills = try folder()
        defer { try? FileManager.default.removeItem(at: skills) }
        let skill = skills.appendingPathComponent("deploy")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try "---\nname: deploy\ndescription: Ship it\n---\nRun the checks first.\n".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let commands = Commands(skills: SkillCatalog.discover(in: [skills]))
        let expanded = commands.expand("/skill:deploy to staging")
        #expect(expanded.contains("<skill name=\"deploy\""))
        #expect(expanded.contains("Run the checks first."))
        #expect(expanded.hasSuffix("\n\nto staging"))
        #expect(commands.listing.first?["name"] as? String == "skill:deploy")
        #expect(commands.listing.first?["source"] as? String == "skill")
    }

    @Test func whatNamesNoCommandIsSentAsTyped() {
        let commands = Commands()
        #expect(commands.expand("/usr/bin is on my PATH") == "/usr/bin is on my PATH")
        #expect(commands.expand("/skill:missing now") == "/skill:missing now")
        #expect(commands.expand("plain") == "plain")
    }

    @Test func anEarlierFolderOverridesALaterOne() throws {
        let first = try folder(), second = try folder()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        try "mine".write(to: first.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        try "theirs".write(to: second.appendingPathComponent("plan.md"), atomically: true, encoding: .utf8)
        #expect(Commands(templates: Commands.templates(in: [first, second])).expand("/plan") == "mine")
    }
}
