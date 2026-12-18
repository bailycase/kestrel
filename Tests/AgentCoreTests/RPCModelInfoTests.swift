import Foundation
import Testing
@testable import AgentCore

struct RPCModelInfoTests {
    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func roundTripsWithThinkingLevels() throws {
        let model = RPCModelInfo(
            id: "deepseek-flash", name: "deepseek-flash", provider: "deepseek",
            contextWindow: 1_048_576, maxTokens: 393_216,
            thinkingLevels: ["low", "high", "max"]
        )
        #expect(try JSONDecoder().decode(RPCModelInfo.self, from: JSONEncoder().encode(model)) == model)
    }

    @Test func roundTripsWithoutThinkingLevels() throws {
        let model = RPCModelInfo(
            id: "deepseek-v4-pro", name: "deepseek-v4-pro", provider: "deepseek",
            contextWindow: 1_048_576, maxTokens: 393_216
        )
        #expect(try JSONDecoder().decode(RPCModelInfo.self, from: JSONEncoder().encode(model)) == model)
    }

    @Test func usesModelWireFieldNames() throws {
        let object = try jsonObject(
            RPCModelInfo(
                id: "claude-sonnet-4-20250514", name: "Claude Sonnet 4", provider: "anthropic",
                contextWindow: 200_000, maxTokens: 16_384, thinkingLevels: ["off", "high"]
            )
        )
        #expect(object["id"] as? String == "claude-sonnet-4-20250514")
        #expect(object["name"] as? String == "Claude Sonnet 4")
        #expect(object["provider"] as? String == "anthropic")
        #expect(object["contextWindow"] as? Int == 200_000)
        #expect(object["maxTokens"] as? Int == 16_384)
        #expect(object["thinkingLevels"] as? [String] == ["off", "high"])
        #expect(
            Set(object.keys)
                == ["id", "name", "provider", "contextWindow", "maxTokens", "thinkingLevels"]
        )
    }

    @Test func omitsThinkingLevelsWhenNil() throws {
        let model = RPCModelInfo(
            id: "deepseek-v4-pro", name: "deepseek-v4-pro", provider: "deepseek",
            contextWindow: 1_048_576, maxTokens: 393_216
        )
        let object = try jsonObject(model)
        #expect(object["thinkingLevels"] == nil)
        #expect(Set(object.keys) == ["id", "name", "provider", "contextWindow", "maxTokens"])
    }

    @Test func decodesAnAbsentThinkingLevelsAsNil() throws {
        let data = Data(#"{"id":"m","name":"M","provider":"p","contextWindow":1000,"maxTokens":100}"#.utf8)
        let model = try JSONDecoder().decode(RPCModelInfo.self, from: data)
        #expect(model.thinkingLevels == nil)

        // Unknown metadata fields are ignored.
        let full = Data(
            #"{"id":"m","name":"M","provider":"p","api":"anthropic-messages","contextWindow":1000,"maxTokens":100,"reasoning":true,"input":["text"],"cost":{"input":3.0}}"#.utf8
        )
        #expect(try JSONDecoder().decode(RPCModelInfo.self, from: full) == model)
    }

    /// The catalog's facts fit the wire type: nothing `get_available_models` returns for
    /// these two models is lost when it becomes an `RPCModelInfo`.
    @Test func catalogEntriesFitTheWireType() throws {
        let flash = try #require(ModelCatalog.model(id: "deepseek-flash"))
        let pro = try #require(ModelCatalog.model(id: "deepseek-v4-pro"))

        let models = [flash, pro].map { info in
            RPCModelInfo(
                id: info.id, name: info.name, provider: "deepseek",
                contextWindow: info.contextWindow, maxTokens: info.maxOutputTokens,
                thinkingLevels: info.thinkingLevels.isEmpty ? nil : info.thinkingLevels
            )
        }
        #expect(models.count == ModelCatalog.known.count)

        let decoded = try JSONDecoder().decode([RPCModelInfo].self, from: JSONEncoder().encode(models))
        #expect(decoded == models)
        #expect(decoded.map(\.id) == ModelCatalog.known.map(\.id))

        #expect(decoded[0].contextWindow == 1_048_576)
        #expect(decoded[0].maxTokens == 393_216)
        #expect(decoded[0].thinkingLevels == ["low", "high", "max"])

        // The pro model publishes no effort levels, so the field stays off the wire.
        #expect(decoded[1].thinkingLevels == nil)
        #expect(try jsonObject(decoded[1])["thinkingLevels"] == nil)
    }
}
