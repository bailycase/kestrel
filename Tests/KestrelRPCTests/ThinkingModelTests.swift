#if os(macOS)
import Foundation
import Testing
@testable import KestrelRPC

struct ThinkingModelTests {
    @Test func astraRPCUsesOnlyItsPublishedResponsesEfforts() {
        let metadata = Server.openAIThinkingMetadata(for: "gpt-6.3-astra")
        #expect(metadata.levels == ["low", "medium", "high", "xhigh", "max"])
        #expect(!metadata.supportsOff)

        let map = Server.levelMap(metadata.levels, supportsOff: metadata.supportsOff)
        #expect(map["off"] is NSNull)
        #expect(map["minimal"] is NSNull)
        #expect(map["low"] as? String == "low")
        #expect(map["xhigh"] as? String == "xhigh")
        #expect(map["max"] as? String == "max")
    }

    @Test func genericOpenAIRPCMetadataKeepsItsExistingChoices() {
        let metadata = Server.openAIThinkingMetadata(for: "fixture-model")
        #expect(metadata.levels == ["low", "medium", "high", "max"])
        #expect(metadata.supportsOff)

        let map = Server.levelMap(metadata.levels, supportsOff: metadata.supportsOff)
        #expect(map["off"] as? String == "off")
        #expect(map["xhigh"] is NSNull)
        #expect(map["max"] as? String == "max")
    }
}
#endif
