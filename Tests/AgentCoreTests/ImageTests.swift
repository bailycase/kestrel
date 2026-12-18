import Foundation
import Testing
@testable import AgentCore

/// Image messages across native sessions, provider requests, and RPC prompts.
struct ImageTests {
    /// Base64 fixtures for wire and persistence round trips.
    private let png = ImageAttachment(data: "iVBORw0KGgoAAAANSUhEUg==", mimeType: "image/png")
    private let jpeg = ImageAttachment(data: "/9j/4AAQSkZJRg==", mimeType: "image/jpeg")

    private func jsonObject(_ value: Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Message

    @Test func userImagesRoundTripThroughCodable() throws {
        let message = Message.userImages(text: "What changed here?", images: [png, jpeg])
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(Message.self, from: data) == message)

        // Text may be empty: the images are the whole message.
        let imagesOnly = Message.userImages(text: "", images: [png])
        let onlyData = try JSONEncoder().encode(imagesOnly)
        #expect(try JSONDecoder().decode(Message.self, from: onlyData) == imagesOnly)

        // The case keeps its own role, so a reader that does not know it fails loudly
        // instead of replaying the text without the images.
        let object = try jsonObject(message)
        #expect(object["role"] as? String == "userImages")
        #expect(object["text"] as? String == "What changed here?")
        let images = try #require(object["images"] as? [[String: Any]])
        #expect(images.count == 2)
        #expect(images[0]["data"] as? String == png.data)
        #expect(images[0]["mimeType"] as? String == "image/png")

        // A plain user message is unchanged, and both count as user messages to the loop.
        #expect(try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(Message.user("hi"))) == .user("hi"))
        #expect(message.isUserOrTool)
        #expect(Message.user("hi").isUserOrTool)
    }

    // MARK: - Provider

    @Test func providerSendsTextPartAndOneDataURLPerImage() throws {
        let provider = OpenAIProvider(baseURL: URL(string: "https://example.com")!, apiKey: "k")
        let request = ChatRequest(
            model: "m",
            messages: [.userImages(text: "Compare these", images: [png, jpeg])]
        )
        let urlRequest = try provider.makeURLRequest(request)
        let body = try #require(try JSONSerialization.jsonObject(with: urlRequest.httpBody!) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let user = try #require(messages.last)
        #expect(user["role"] as? String == "user")

        let parts = try #require(user["content"] as? [[String: Any]])
        #expect(parts.count == 3)

        #expect(parts[0]["type"] as? String == "text")
        #expect(parts[0]["text"] as? String == "Compare these")

        #expect(parts[1]["type"] as? String == "image_url")
        let first = try #require(parts[1]["image_url"] as? [String: Any])
        #expect(first["url"] as? String == "data:image/png;base64,\(png.data)")

        #expect(parts[2]["type"] as? String == "image_url")
        let second = try #require(parts[2]["image_url"] as? [String: Any])
        #expect(second["url"] as? String == "data:image/jpeg;base64,\(jpeg.data)")
    }

    @Test func providerOmitsEmptyTextPart() throws {
        let provider = OpenAIProvider(apiKey: "fixture")
        let request = try provider.makeURLRequest(ChatRequest(model: "fixture", messages: [
            .userImages(text: "", images: [png]), .userImages(text: "caption", images: []), .user("hi"),
        ]))
        let bytes = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        try #require(messages.count == 3)
        let parts = try #require(messages[0]["content"] as? [[String: Any]])
        try #require(parts.count == 1)
        #expect(parts[0]["type"] as? String == "image_url")
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[1]["content"] as? String == "caption")
        #expect(messages[2]["content"] as? String == "hi")
    }

    // MARK: - Native session

    @Test func nativeSessionRoundTripsUserImages() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("session-image-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("images.harness-session")

        let messages: [Message] = [
            .userImages(text: "What is in this screenshot?", images: [png]),
            .assistant(AssistantTurn(text: "A terminal.")),
            .userImages(text: "", images: [png, jpeg]),
        ]
        let store = try SessionStore(url: url, id: "images", workingDirectory: directory)
        try store.append(messages)
        #expect(try SessionStore.read(at: url).context == messages)
    }

    // MARK: - RPC prompt

    @Test func rpcPromptCarriesImages() throws {
        // Prompt images are content blocks with an explicit type.
        let wire = """
        {"type":"prompt","message":"What is this?","images":[{"type":"image","data":"\(png.data)","mimeType":"image/png"}]}
        """
        let command = try JSONDecoder().decode(RPCCommand.self, from: Data(wire.utf8))
        #expect(command == .prompt(
            message: "What is this?",
            streamingBehavior: nil,
            images: [RPCImagePayload(data: png.data, mimeType: "image/png")]
        ))

        // Re-encoding writes the same shape back.
        let object = try jsonObject(command)
        #expect(object["type"] as? String == "prompt")
        #expect(object["message"] as? String == "What is this?")
        let images = try #require(object["images"] as? [[String: Any]])
        #expect(images.count == 1)
        #expect(images[0]["type"] as? String == "image")
        #expect(images[0]["data"] as? String == png.data)
        #expect(images[0]["mimeType"] as? String == "image/png")

        // Absent images are absent from the wire, not an empty array.
        let plain = RPCCommand.prompt(message: "Hello", streamingBehavior: .steer)
        #expect(Set(try jsonObject(plain).keys) == ["type", "message", "streamingBehavior"])
        let decodedPlain = try JSONDecoder().decode(RPCCommand.self, from: Data(#"{"type":"prompt","message":"Hi"}"#.utf8))
        #expect(decodedPlain == .prompt(message: "Hi"))
    }

    // MARK: - Compaction

    @Test func compactionTranscriptDescribesImages() {
        let transcript = Compactor.render([
            .userImages(text: "Compare", images: [png, jpeg]),
            .userImages(text: "", images: [png]),
        ])
        #expect(transcript == "USER: Compare [2 image(s)]\n\nUSER:  [1 image(s)]")
    }
}
