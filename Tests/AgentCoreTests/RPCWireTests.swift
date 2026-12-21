import Foundation
import Testing
@testable import AgentCore

struct RPCWireTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Commands

    @Test func commandsRoundTrip() throws {
        let commands: [RPCCommand] = [
            .prompt(message: "Hello"),
            .prompt(message: "Change direction", streamingBehavior: .steer),
            .prompt(message: "Summarize when finished", streamingBehavior: .followUp),
            .prompt(
                message: "What is in this image?",
                images: [RPCImagePayload(data: "iVBORw0KGgo=", mimeType: "image/png")]
            ),
            .abort,
            .getState,
            .getMessages,
            .getSessionStats,
            .getAvailableModels,
            .getAvailableThinkingLevels,
            .setModel(provider: "anthropic", modelId: "claude-sonnet-4-20250514"),
            .setThinkingLevel(level: "high"),
            .setServiceTier(tier: "fast"),
            .compact(),
            .compact(customInstructions: "Focus on code changes"),
            .setAutoCompaction(enabled: true),
            .setAutoCompaction(enabled: false),
            .getCommands,
            .unknown(type: "new_session"),
        ]
        for command in commands {
            #expect(try roundTrip(command) == command)
        }
    }

    @Test func promptUsesWireFieldNames() throws {
        let object = try jsonObject(RPCCommand.prompt(message: "Hello", streamingBehavior: .steer))
        #expect(object["type"] as? String == "prompt")
        #expect(object["message"] as? String == "Hello")
        #expect(object["streamingBehavior"] as? String == "steer")
        #expect(Set(object.keys) == ["type", "message", "streamingBehavior"])

        // An omitted streaming behavior must stay absent.
        #expect(Set(try jsonObject(RPCCommand.prompt(message: "Hello")).keys) == ["type", "message"])
    }

    @Test func promptImagesUseWireContentBlocks() throws {
        let image = RPCImagePayload(data: "iVBORw0KGgo=", mimeType: "image/png")
        let object = try jsonObject(RPCCommand.prompt(message: "Look", images: [image]))
        let images = try #require(object["images"] as? [[String: Any]])
        #expect(images.count == 1)
        #expect(images[0]["type"] as? String == "image")
        #expect(images[0]["data"] as? String == "iVBORw0KGgo=")
        #expect(images[0]["mimeType"] as? String == "image/png")
        #expect(Set(images[0].keys) == ["type", "data", "mimeType"])

        // No images, no field: absent stays absent through a round trip.
        #expect(try jsonObject(RPCCommand.prompt(message: "Look"))["images"] == nil)
    }

    @Test func toolResponseKeepsPlainTextAStringAndCarriesPicturesAsBlocks() throws {
        let plain = try jsonObject(RPCCommand.toolResponse(id: "hosttool_1", content: "done", isError: false))
        #expect(plain["content"] as? String == "done", "a response with no pictures reads as hosts before blocks wrote it")

        let image = RPCImagePayload(data: "iVBORw0KGgo=", mimeType: "image/png")
        let command = RPCCommand.toolResponse(id: "hosttool_2", content: "the window", isError: false, images: [image])
        let blocks = try #require(try jsonObject(command)["content"] as? [[String: Any]])
        #expect(blocks.map { $0["type"] as? String } == ["text", "image"])
        #expect(blocks[0]["text"] as? String == "the window")
        #expect(blocks[1]["data"] as? String == "iVBORw0KGgo=" && blocks[1]["mimeType"] as? String == "image/png")
        #expect(try roundTrip(command) == command)
        #expect(try roundTrip(RPCCommand.toolResponse(id: "x", content: "a", isError: true)) == .toolResponse(id: "x", content: "a", isError: true))
    }

    @Test func toolResponseBlocksJoinTheirTextAndSkipWhatTheyCannotRead() throws {
        let line = #"{"type":"tool_response","id":"h","isError":false,"content":[{"type":"text","text":"one"},{"type":"audio","data":"x"},"#
            + #"{"type":"image","data":"AAAA","mimeType":"image/jpeg"},{"type":"image","data":""},{"type":"text","text":"two"}]}"#
        let command = try JSONDecoder().decode(RPCCommand.self, from: Data(line.utf8))
        #expect(command == .toolResponse(id: "h", content: "one\ntwo", isError: false,
                                         images: [RPCImagePayload(data: "AAAA", mimeType: "image/jpeg")]))
        // Only a picture: no empty text block ahead of it.
        let picture = RPCToolResponseContent(text: "", images: [RPCImagePayload(data: "AAAA", mimeType: "image/png")])
        #expect(RPCToolResponseContent(picture.blocks) == picture)
        guard case .array(let only) = picture.blocks else { Issue.record("blocks are a list"); return }
        #expect(only.count == 1)
    }

    @Test func getMessagesIsJustItsType() throws {
        let object = try jsonObject(RPCCommand.getMessages)
        #expect(object["type"] as? String == "get_messages")
        #expect(Set(object.keys) == ["type"])
    }

    @Test func setModelNamesProviderAndModelId() throws {
        let object = try jsonObject(RPCCommand.setModel(provider: "anthropic", modelId: "claude-sonnet-4-20250514"))
        #expect(object["type"] as? String == "set_model")
        #expect(object["provider"] as? String == "anthropic")
        #expect(object["modelId"] as? String == "claude-sonnet-4-20250514")
        #expect(Set(object.keys) == ["type", "provider", "modelId"])
    }

    @Test func setAutoCompactionNamesEnabled() throws {
        let object = try jsonObject(RPCCommand.setAutoCompaction(enabled: true))
        #expect(object["type"] as? String == "set_auto_compaction")
        #expect(object["enabled"] as? Bool == true)
        #expect(Set(object.keys) == ["type", "enabled"])

        // An explicit false is still a field, not an omission.
        let off = try jsonObject(RPCCommand.setAutoCompaction(enabled: false))
        #expect(off["enabled"] as? Bool == false)
        #expect(Set(off.keys) == ["type", "enabled"])
    }

    @Test func setAutoCompactionWithoutEnabledDecodesToFalse() throws {
        let data = Data(#"{"type":"set_auto_compaction"}"#.utf8)
        let command = try JSONDecoder().decode(RPCCommand.self, from: data)
        #expect(command == .setAutoCompaction(enabled: false))

        // A flag of the wrong type costs the value, not the record.
        let odd = try JSONDecoder().decode(RPCCommand.self, from: Data(#"{"type":"set_auto_compaction","enabled":"yes"}"#.utf8))
        #expect(odd == .setAutoCompaction(enabled: false))
    }

    @Test func getAvailableModelsIsJustItsType() throws {
        let object = try jsonObject(RPCCommand.getAvailableModels)
        #expect(object["type"] as? String == "get_available_models")
        #expect(Set(object.keys) == ["type"])
    }

    @Test func unknownMethodDecodesAndReEncodes() throws {
        let data = Data(#"{"id":"req-1","type":"switch_session","sessionPath":"/tmp/s.jsonl"}"#.utf8)
        let command = try JSONDecoder().decode(RPCCommand.self, from: data)
        #expect(command == .unknown(type: "switch_session"))

        let object = try jsonObject(command)
        #expect(object["type"] as? String == "switch_session")
        #expect(Set(object.keys) == ["type"])
    }

    @Test func decodingNeverThrowsOnOddFields() throws {
        // A field of the wrong type costs the field, not the record.
        let settled = try JSONDecoder().decode(RPCEvent.self, from: Data(#"{"type":"agent_settled","aborted":"yes"}"#.utf8))
        #expect(settled == .agentSettled(aborted: false))

        // A record with no usable type is still a record.
        let typeless = try JSONDecoder().decode(RPCEvent.self, from: Data(#"{"foo":1}"#.utf8))
        #expect(typeless == .unknown(type: ""))

        let prompt = try JSONDecoder().decode(RPCCommand.self, from: Data(#"{"type":"prompt","message":"Hi","streamingBehavior":"later"}"#.utf8))
        #expect(prompt == .prompt(message: "Hi"))
    }

    // MARK: - Events

    @Test func eventsRoundTrip() throws {
        let call = RPCToolCallPayload(id: "call_1", name: "bash", arguments: .object(["command": .string("ls")]))
        let assistant = RPCMessagePayload(role: "assistant", text: "Hi", toolCalls: [call])
        let toolResult = RPCMessagePayload(role: "toolResult", text: "ok", toolCallId: "call_1", toolName: "bash", isError: false)
        let events: [RPCEvent] = [
            .agentStart,
            .agentSettled(aborted: false),
            .agentSettled(aborted: true),
            .turnStart,
            .turnEnd(message: assistant, toolResults: [toolResult]),
            .turnEnd(message: nil, toolResults: []),
            .messageStart(message: RPCMessagePayload(role: "user", text: "Review this")),
            .messageUpdate(
                usage: .object(["input": .number(100), "output": .number(1), "totalTokens": .number(101)]),
                event: RPCAssistantMessageEvent(type: "text_delta", contentIndex: 0, delta: "Hello ")
            ),
            .messageUpdate(
                usage: nil,
                event: RPCAssistantMessageEvent(type: "toolcall_end", contentIndex: 1, toolCall: call)
            ),
            .messageEnd(message: assistant),
            .toolExecutionStart(toolCallId: "call_1", toolName: "bash", args: .object(["command": .string("ls")])),
            .toolExecutionUpdate(
                toolCallId: "call_1", toolName: "bash", args: .object(["command": .string("ls")]),
                partialResult: .object(["content": .array([])])
            ),
            .toolExecutionEnd(
                toolCallId: "call_1", toolName: "bash", result: .object(["content": .array([])]),
                isError: false, durationMs: 12
            ),
            // No duration when the tool never ran.
            .toolExecutionEnd(toolCallId: "call_1", toolName: "bash", result: nil, isError: true, durationMs: nil),
            .queueUpdate(steering: ["Change direction"], followUp: ["Summarize when finished"]),
            .compactionStart(reason: "threshold"),
            .compactionEnd(
                reason: "threshold", result: .object(["summary": .string("Summary of conversation")]),
                aborted: false, willRetry: true, errorMessage: nil
            ),
            .compactionEnd(reason: nil, result: nil, aborted: true, willRetry: false, errorMessage: "boom"),
            .unknown(type: "entry_appended"),
        ]
        for event in events {
            #expect(try roundTrip(event) == event)
        }
    }

    @Test func messageUpdateCarriesUsageAndTheDelta() throws {
        let event = RPCEvent.messageUpdate(
            usage: .object(["input": .number(100), "output": .number(1), "totalTokens": .number(101)]),
            event: RPCAssistantMessageEvent(type: "text_delta", contentIndex: 0, delta: "Hello ")
        )
        let object = try jsonObject(event)
        #expect(object["type"] as? String == "message_update")
        #expect(Set(object.keys) == ["type", "usage", "assistantMessageEvent"])

        let update = try #require(object["assistantMessageEvent"] as? [String: Any])
        #expect(Set(update.keys) == ["type", "contentIndex", "delta"])
        #expect(update["type"] as? String == "text_delta")
        #expect(update["contentIndex"] as? Int == 0)
        #expect(update["delta"] as? String == "Hello ")
    }

    @Test func toolExecutionEndCarriesItsFacts() throws {
        let event = RPCEvent.toolExecutionEnd(
            toolCallId: "call_abc123", toolName: "bash",
            result: .object(["content": .array([.object(["type": .string("text"), "text": .string("complete output")])])]),
            isError: false, durationMs: 12
        )
        let object = try jsonObject(event)
        #expect(object["type"] as? String == "tool_execution_end")
        #expect(object["toolCallId"] as? String == "call_abc123")
        #expect(object["toolName"] as? String == "bash")
        #expect(object["isError"] as? Bool == false)
        #expect(object["durationMs"] as? Double == 12)
        #expect(object["result"] != nil)
        #expect(Set(object.keys) == ["type", "toolCallId", "toolName", "result", "isError", "durationMs"])
    }
}
