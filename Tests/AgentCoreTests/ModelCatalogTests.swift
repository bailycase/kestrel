import Foundation
import Testing
@testable import AgentCore

struct ModelCatalogTests {
    @Test func looksUpKnownModels() throws {
        let flash = try #require(ModelCatalog.model(id: "deepseek-flash"))
        #expect(flash.id == "deepseek-flash")
        #expect(flash.supportsThinking)
        #expect(flash.supportsImages)
        #expect(flash.thinkingLevels == ["low", "high", "max"])
        #expect(flash.defaultThinkingLevel == "high")

        let pro = try #require(ModelCatalog.model(id: "deepseek-v4-pro"))
        #expect(pro.id == "deepseek-v4-pro")
        #expect(pro.supportsThinking)
        #expect(pro.supportsImages == false)
        #expect(pro.thinkingLevels.isEmpty)
        #expect(pro.defaultThinkingLevel == nil)

        #expect(ModelCatalog.known.map(\.id) == ["deepseek-flash", "deepseek-v4-pro"])
    }

    @Test func unknownModelReturnsNil() {
        #expect(ModelCatalog.model(id: "deepseek-nope") == nil)
        #expect(ModelCatalog.model(id: "") == nil)
        #expect(ModelCatalog.model(id: "DeepSeek-Flash") == nil)
        #expect(ModelCatalog.thinkingLevels(for: "deepseek-nope").isEmpty)
        #expect(ModelCatalog.normalizedThinkingLevel("high", for: "deepseek-nope") == nil)
        #expect(ModelCatalog.normalizedThinkingLevel(nil, for: "deepseek-nope") == nil)
    }

    @Test func publishedNumbersAreExact() throws {
        for id in ["deepseek-flash", "deepseek-v4-pro"] {
            let info = try #require(ModelCatalog.model(id: id))
            #expect(info.contextWindow == 1_048_576)
            #expect(info.maxOutputTokens == 393_216)
        }
    }

    @Test func givenLevelIsKept() {
        #expect(ModelCatalog.normalizedThinkingLevel("low", for: "deepseek-flash") == "low")
        #expect(ModelCatalog.normalizedThinkingLevel("max", for: "deepseek-flash") == "max")
        #expect(ModelCatalog.normalizedThinkingLevel(" high ", for: "deepseek-flash") == "high")
        #expect(ModelCatalog.normalizedThinkingLevel("MAX", for: "deepseek-flash") == "max")
    }

    @Test func missingLevelFallsBackToDefault() {
        #expect(ModelCatalog.normalizedThinkingLevel(nil, for: "deepseek-flash") == "high")
        #expect(ModelCatalog.normalizedThinkingLevel("", for: "deepseek-flash") == "high")
        #expect(ModelCatalog.normalizedThinkingLevel("   ", for: "deepseek-flash") == "high")
    }

    @Test func invalidLevelFallsBackToDefault() {
        #expect(ModelCatalog.normalizedThinkingLevel("turbo", for: "deepseek-flash") == "high")
        #expect(ModelCatalog.normalizedThinkingLevel("minimal", for: "deepseek-flash") == "high")
    }

    @Test func modelWithoutPublishedLevelsPassesLevelThrough() {
        #expect(ModelCatalog.normalizedThinkingLevel("low", for: "deepseek-v4-pro") == "low")
        // No level and no published default: send no thinking parameter at all.
        #expect(ModelCatalog.normalizedThinkingLevel(nil, for: "deepseek-v4-pro") == nil)
        #expect(ModelCatalog.normalizedThinkingLevel("", for: "deepseek-v4-pro") == nil)
    }

    @Test func modelWithoutThinkingNeverGetsALevel() {
        // Not part of the shipped catalog: built here only to cover the branch.
        let plain = ModelInfo(
            id: "test-plain",
            name: "test-plain",
            contextWindow: 1_000,
            maxOutputTokens: 100,
            supportsThinking: false,
            thinkingLevels: ["low", "high"],
            defaultThinkingLevel: "high",
            supportsImages: false
        )
        #expect(ModelCatalog.normalizedThinkingLevel(nil, for: plain) == nil)
        #expect(ModelCatalog.normalizedThinkingLevel("low", for: plain) == nil)
        #expect(ModelCatalog.normalizedThinkingLevel("bogus", for: plain) == nil)
    }

    @Test func thinkingLevelsForModel() {
        #expect(ModelCatalog.thinkingLevels(for: "deepseek-flash") == ["low", "high", "max"])
        #expect(ModelCatalog.thinkingLevels(for: "deepseek-v4-pro").isEmpty)
        #expect(ModelCatalog.thinkingLevels(for: "deepseek-nope").isEmpty)
    }
}
