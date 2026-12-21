import Testing
@testable import AgentCore
@testable import KestrelRPC

struct ImageProviderTests {
    private final class Account: ChatProvider {
        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
            Issue.record("Unexpected account request")
            return AsyncThrowingStream { $0.finish() }
        }
    }

    @Test func hostGetsOnlyTheRequestedPictureAndPrompt() async throws {
        let primary = Account()
        let host = KestrelServer.imageProvider("@host", primaryID: "openai-api", primary: primary, host: { model, system, prompt, data, mime in
            #expect(model == "other/reader")
            #expect(system.contains("describe images"))
            #expect(prompt.contains("label?"))
            #expect(data == "YQ==" && mime == "image/png")
            return "Save"
        }) { _ in Issue.record("Host must not use a provider account"); return nil }
        let reader = ImageDescriber(candidates: [.init(provider: try #require(host), model: "other/reader", label: "host")])
        let messages = await reader.describing([.userImages(text: "label?", images: [.init(data: "YQ==", mimeType: "image/png")])])
        guard case .user(let text) = messages.first else { Issue.record("Expected description"); return }
        #expect(text.contains("Save"))
        #expect(KestrelServer.imageProvider("@host", primaryID: "openai-api", primary: primary, host: nil) { _ in primary } == nil)
    }

    @Test func openAIAndOpenAIAPIHaveSeparateAccounts() {
        let api = Account(), subscription = Account()
        func provider(_ id: String) -> Account? {
            KestrelServer.imageProvider(id, primaryID: "openai-api", primary: api, host: nil) { name in
                #expect(name == "openai")
                return subscription
            } as? Account
        }
        #expect(provider("openai") === subscription)
        #expect(provider("openai-api") === api)
    }
}
