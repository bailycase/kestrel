import Foundation
import Testing
@testable import AgentCore

@Suite("Pictures in tool results")
struct ToolImageTests {
    private let shot = ImageAttachment(data: "aGk=", mimeType: "image/png")

    @Test func anAPIWithTextOnlyResultsGetsThePicturesAsOneUserMessageAfterTheBatch() {
        let history: [Message] = [
            .user("look"),
            .assistant(AssistantTurn(text: "")),
            .tool(ToolMessage(callID: "a", name: "screenshot", content: "taken", isError: false, images: [shot])),
            .tool(ToolMessage(callID: "b", name: "read", content: "text", isError: false)),
            .assistant(AssistantTurn(text: "done")),
        ]
        let wire = history.carryingToolImagesAsUserMessages()
        #expect(wire.count == 6)
        #expect(wire[4] == .userImages(text: "Images returned by screenshot:", images: [shot]))
        #expect(wire[5] == history[4])
        // A history with no pictures is sent as it is.
        #expect(Array(history.prefix(2)).carryingToolImagesAsUserMessages() == Array(history.prefix(2)))
    }

    @Test func anthropicTakesThePictureInsideTheResult() {
        let wire = AnthropicProvider.wireMessages([
            .tool(ToolMessage(callID: "a", name: "screenshot", content: "taken", isError: false, images: [shot])),
        ])
        guard case .array(let blocks) = wire.first?["content"], case .array(let content) = blocks.first?["content"] else {
            Issue.record("the result has no content blocks")
            return
        }
        #expect(content.count == 2)
        #expect(content.first?["text"] == .string("taken"))
        #expect(content.last?["source"]?["data"] == .string("aGk="))
    }

    @Test func aSavedResultKeepsItsPicturesAndAnOlderOneReadsWithout() throws {
        let message = ToolMessage(callID: "a", name: "screenshot", content: "taken", isError: false, images: [shot])
        #expect(try JSONDecoder().decode(ToolMessage.self, from: JSONEncoder().encode(message)) == message)
        let older = try JSONDecoder().decode(ToolMessage.self, from: Data(#"{"callID":"a","name":"read","content":"x","isError":false}"#.utf8))
        #expect(older.images == nil)
        #expect(ToolMessage(callID: "a", name: "read", content: "x", isError: false, images: []).images == nil)
    }
}
