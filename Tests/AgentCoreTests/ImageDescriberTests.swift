import Foundation
import Testing
@testable import AgentCore

/// Pictures as words for a model that can't view them; the conversation keeps the pictures.
struct ImageDescriberTests {
    private let picture = ImageAttachment(data: "iVBORw0KGgo=", mimeType: "image/png")

    @Test func aPictureIsDescribedOnceAndTheDescriptionIsKept() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("describe-\(UUID().uuidString).image-descriptions")
        defer { try? FileManager.default.removeItem(at: file) }
        let describer = ScriptedProvider([.turn(AssistantTurn(text: "A red button labelled Save."))])
        let images = ImageDescriber(candidates: [.init(provider: describer, model: "seeing", label: "acme/seeing")], file: file)
        let messages: [Message] = [.userImages(text: "What is this?", images: [picture]),
                                   .tool(ToolMessage(callID: "c", name: "screenshot", content: "shot", isError: false, images: [picture]))]
        let sent = await images.describing(messages)
        guard case .user(let words) = sent[0], case .tool(let result) = sent[1] else { Issue.record("shape \(sent)"); return }
        #expect(words.hasPrefix("What is this?\n[Image description by acme/seeing"))
        #expect(words.contains("A red button labelled Save."))
        #expect(result.images == nil && result.content.contains("A red button labelled Save."))
        #expect(describer.requests.count == 1, "the same picture is described once")

        let reopened = ImageDescriber(candidates: [.init(provider: ScriptedProvider([]), model: "seeing", label: "acme/seeing")], file: file)
        #expect(await reopened.describing(messages) == sent, "a restart reads the kept description")
    }

    @Test func aPictureNoOneCouldDescribeIsLeftOutWithALine() async {
        let images = ImageDescriber(candidates: [.init(provider: ScriptedProvider([.failure(ProviderError.stream("down"))]), model: "m", label: "a/m")])
        let sent = await images.describing([.userImages(text: "", images: [picture])])
        #expect(sent == [.user(ImageDescriber.omitted)])
    }
}
