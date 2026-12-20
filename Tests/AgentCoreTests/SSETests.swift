import Foundation
import Testing
@testable import AgentCore

struct StreamAssemblerTests {
    private func consume(_ payloads: [String]) throws -> (AssistantTurn, Usage?) {
        var assembler = StreamAssembler()
        for payload in payloads {
            _ = try assembler.consume(payload: payload)
        }
        for event in try assembler.finish() {
            if case .done(let turn, let usage) = event { return (turn, usage) }
        }
        throw ProviderError.stream("no done event")
    }

    /// Every event, in order, for tests about progress rather than the final turn.
    private func events(_ payloads: [String]) throws -> [ProviderEvent] {
        var assembler = StreamAssembler()
        var collected: [ProviderEvent] = []
        for payload in payloads {
            collected += try assembler.consume(payload: payload)
        }
        collected += try assembler.finish()
        return collected
    }

    @Test func duplicateToolCallIDsAreMadeUnique() throws {
        let (turn, _) = try consume([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_same","function":{"name":"read","arguments":"{}"}},{"index":1,"id":"call_same","function":{"name":"write","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#,
            "[DONE]",
        ])

        #expect(turn.toolCalls.count == 2)
        #expect(Set(turn.toolCalls.map(\.id)).count == 2)
        #expect(turn.toolCalls[0].id == "call_same")
        #expect(turn.toolCalls[1].id == "call_same_2")
        #expect(turn.toolCalls.map(\.name) == ["read", "write"])
    }

    @Test func preservesCallOrderAcrossGeneratedAndProviderSuffixes() throws {
        let ids = ["", "call_0", "call_0_3", "call_0", "call_0_2", "call_0", "e\u{301}", "é", "é_2", "é"]
        let expected = ["call_0", "call_0_2", "call_0_3", "call_0_4", "call_0_2_2", "call_0_5",
                        "e\u{301}", "é_2", "é_2_2", "é_3"]
        let calls = ids.enumerated().reversed().map { index, id in
            ["index": index, "id": id, "function": ["name": "read", "arguments": "{\"path\":\"file-\(index)\"}"]] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "choices": [["delta": ["tool_calls": calls], "finish_reason": "tool_calls"]],
        ])
        let collected = try events([String(decoding: data, as: UTF8.self), "[DONE]"])
        guard case .done(let turn, _)? = collected.last else {
            Issue.record("missing complete turn")
            return
        }
        let finished = collected.compactMap { event -> ToolCall? in
            if case .toolCallFinished(_, let call) = event { return call }
            return nil
        }
        #expect(finished == turn.toolCalls)
        #expect(turn.toolCalls.map { Array($0.id.utf8) } == expected.map { Array($0.utf8) })
        #expect(turn.toolCalls.map(\.arguments) == ids.indices.map { "{\"path\":\"file-\($0)\"}" })
    }

    @Test func publishesToolCallProgressThenTheTurn() throws {
        let collected = try events([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{"name":"read","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.txt\"}"}}]},"finish_reason":"tool_calls"}]}"#,
            "[DONE]",
        ])

        var kinds: [String] = []
        var fragments: [String] = []
        var finished: ToolCall?
        for event in collected {
            switch event {
            case .toolCallStarted(let index, let id, let name):
                kinds.append("started")
                #expect(index == 0)
                #expect(id == "call_a")
                #expect(name == "read")
            case .toolCallDelta(_, let fragment):
                kinds.append("delta")
                fragments.append(fragment)
            case .toolCallFinished(_, let call):
                kinds.append("finished")
                finished = call
            case .done(let turn, _):
                kinds.append("done")
                #expect(turn.toolCalls.first?.id == "call_a")
            case .textDelta, .reasoningDelta:
                kinds.append("other")
            }
        }

        #expect(kinds == ["started", "delta", "delta", "finished", "done"])
        #expect(fragments.joined() == #"{"path":"a.txt"}"#)
        #expect(finished?.arguments == #"{"path":"a.txt"}"#)
    }

    @Test func omitsProgressWithoutLosingTextToolsReasoningOrUsage() throws {
        var assembler = StreamAssembler(streamsProgress: false)
        let first = try assembler.consume(payload:
            #"{"choices":[{"delta":{"content":"Checking","reasoning_content":"Plan","tool_calls":[{"id":"call_a","function":{"name":"read","arguments":"{\"path\":"}}]}}]}"#
        )
        let second = try assembler.consume(payload:
            #"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"\"é.txt\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#
        )
        let finished = try assembler.finish()
        try #require(first.count == 1)
        try #require(finished.count == 1)
        #expect(second.isEmpty)
        guard case .textDelta(let text) = first[0],
              case .done(let turn, let usage) = finished[0] else {
            Issue.record("expected a text delta and a complete turn")
            return
        }
        #expect(text == "Checking")
        #expect(turn.text == "Checking")
        #expect(turn.reasoning == "Plan")
        #expect(turn.toolCalls == [ToolCall(id: "call_a", name: "read", arguments: #"{"path":"é.txt"}"#)])
        #expect(usage == Usage(inputTokens: 12, outputTokens: 3))
    }

    @Test func assemblesTextAndUsage() throws {
        let (turn, usage) = try consume([
            #"{"choices":[{"delta":{"content":"Hello"}}]}"#,
            #"{"choices":[{"delta":{"content":" world"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#,
            "[DONE]",
        ])
        #expect(turn.text == "Hello world")
        #expect(turn.toolCalls.isEmpty)
        #expect(turn.finishReason == .stop)
        #expect(usage == Usage(inputTokens: 12, outputTokens: 3))
    }

    @Test(arguments: [
        #"{"prompt_tokens":12}"#,
        #"{"completion_tokens":3}"#,
        #"{"prompt_tokens":12,"completion_tokens":3,"prompt_cache_hit_tokens":13}"#,
    ])
    func doesNotReportPartialOrInconsistentUsage(body: String) throws {
        let (turn, usage) = try consume([
            #"{"choices":[{"delta":{"content":"complete"},"finish_reason":"stop"}]}"#,
            #"{"choices":[],"usage":\#(body)}"#,
            "[DONE]",
        ])
        #expect(turn.text == "complete")
        #expect(usage == nil)
    }

    @Test func concatenatesFragmentedToolArguments() throws {
        let (turn, _) = try consume([
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{"name":"read","arguments":""}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.txt\"}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "[DONE]",
        ])
        #expect(turn.finishReason == .toolCalls)
        #expect(turn.toolCalls.count == 1)
        #expect(turn.toolCalls[0].id == "call_a")
        #expect(turn.toolCalls[0].name == "read")
        #expect(turn.toolCalls[0].arguments == #"{"path":"a.txt"}"#)
        #expect(try turn.toolCalls[0].parsedArguments()["path"]?.stringValue == "a.txt")
    }

    @Test func keepsLongInterleavedArgumentStreamsSeparate() throws {
        let fragment = String(repeating: "abc123", count: 64)
        let chunks = ["first", "second"].map { name in
            ["{\"path\":\"\(name).txt\",\"content\":\""] + Array(repeating: fragment, count: 192) + ["\"}"]
        }
        var payloads = try chunks[0].indices.map { part in
            let calls = [0, 1].map { index -> [String: Any] in
                var call: [String: Any] = ["index": index, "function": ["arguments": chunks[index][part]]]
                if part == 0 {
                    call["id"] = "call_\(index)"
                    call["function"] = ["name": "write", "arguments": chunks[index][part]]
                }
                return call
            }
            let data = try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["tool_calls": calls]]]])
            return String(decoding: data, as: UTF8.self)
        }
        payloads += [#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#, "[DONE]"]
        let (turn, _) = try consume(payloads)
        #expect(turn.toolCalls.map(\.id) == ["call_0", "call_1"])
        #expect(turn.toolCalls.map(\.arguments) == chunks.map { $0.joined() })
    }

    @Test func keepsParallelCallsInIndexOrder() throws {
        let (turn, _) = try consume([
            #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_b","function":{"name":"write","arguments":"{}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_a","function":{"name":"read","arguments":"{}"}}]}}]}"#,
            #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
            "[DONE]",
        ])
        #expect(turn.toolCalls.map(\.id) == ["call_a", "call_b"])
    }

    @Test func consumesCompactAndPaddedFramesWithoutChangingContent() throws {
        var assembler = StreamAssembler(streamsProgress: false)
        let lines = [
            ": keepalive",
            #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#,
            "data:\t",
            #"data: {"choices":[{"delta":{"reasoning_content":"plan"}}]}"#,
            #"data:{"choices":[{"delta":{"tool_calls":[{"id":"call","function":{"name":"read","arguments":"{\"path\":"}}]}}]}"#,
            "data:\u{2002}" + #"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"\"é.txt\"}"}}]}}]}"# + "\t",
            #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":48,"completion_tokens":13}}"#,
            "data:\t[DONE] ",
        ]
        for (index, line) in lines.enumerated() {
            if index == 3 { #expect(!assembler.hasContent) }
            #expect(try assembler.consume(line: line).isEmpty)
        }
        #expect(assembler.sawTerminalPayload)
        let events = try assembler.finish()
        guard case .done(let turn, let usage)? = events.last else {
            Issue.record("missing complete turn")
            return
        }
        #expect(turn.reasoning == "plan")
        #expect(turn.finishReason == .toolCalls)
        #expect(turn.toolCalls.map(\.id) == ["call"])
        #expect(turn.toolCalls.first.map { Array($0.arguments.utf8) } == Array(#"{"path":"é.txt"}"#.utf8))
        #expect(usage == Usage(inputTokens: 48, outputTokens: 13))
    }

    @Test func rejectsMalformedCompactFrames() {
        var assembler = StreamAssembler()
        #expect(throws: ProviderError.stream("unreadable chunk: {not json}")) {
            _ = try assembler.consume(line: "data: {not json}")
        }
    }

    @Test func assemblesReasoning() throws {
        let (turn, _) = try consume([
            #"{"choices":[{"delta":{"reasoning_content":"think "}}]}"#,
            #"{"choices":[{"delta":{"reasoning_content":"more"},"finish_reason":"stop"}]}"#,
            "[DONE]",
        ])
        #expect(turn.reasoning == "think more")
    }

    @Test func interimUsageCannotCompleteTheStream() throws {
        var assembler = StreamAssembler()
        _ = try assembler.consume(payload:
            #"{"choices":[{"delta":{"content":"partial"}}],"usage":{"prompt_tokens":12,"completion_tokens":2}}"#
        )
        #expect(!assembler.sawTerminalPayload)
        #expect(throws: ProviderError.self) { _ = try assembler.finish() }

        _ = try assembler.consume(payload:
            #"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":2}}"#
        )
        #expect(!assembler.sawTerminalPayload)
        _ = try assembler.consume(payload:
            #"{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#
        )
        _ = try assembler.consume(payload: "[DONE]")
        #expect(assembler.sawTerminalPayload)
        let events = try assembler.finish()
        guard case .done(let turn, let usage)? = events.last else {
            Issue.record("expected a completed turn")
            return
        }
        #expect(turn.text == "partial")
        #expect(usage == Usage(inputTokens: 12, outputTokens: 3))
    }

    @Test func throwsWhenStreamEndsEarly() {
        var assembler = StreamAssembler()
        _ = try? assembler.consume(payload: #"{"choices":[{"delta":{"content":"cut"}}]}"#)
        #expect(throws: ProviderError.self) {
            _ = try assembler.finish()
        }
    }

    @Test func surfacesProviderErrorPayload() {
        var assembler = StreamAssembler()
        #expect(throws: ProviderError.self) {
            _ = try assembler.consume(payload: #"{"error":{"message":"rate limited"}}"#)
        }
    }
}

struct WireEncodingTests {
    @Test func encodesToolCallsAndResults() throws {
        let rawArguments = #"{ "path": "dir/é.txt", "lineEnd": "\r\n" }"#
        let call = ToolCall(id: "call_1", name: "read", arguments: rawArguments)
        let turn = AssistantTurn(text: "", reasoning: "why", toolCalls: [call], finishReason: .toolCalls)
        let provider = OpenAIProvider(apiKey: "fixture")
        let request = try provider.makeURLRequest(ChatRequest(model: "fixture", messages: [
            .assistant(turn),
            .assistant(AssistantTurn(text: "hi", reasoning: "why")),
            .tool(ToolMessage(callID: "call_1", name: "read", content: "file body", isError: false)),
        ]))
        let bytes = try #require(request.httpBody)
        // Native paths need no JSON slash escapes. The decoded arguments below
        // must still match the original bytes, including literal backslashes.
        #expect(String(decoding: bytes, as: UTF8.self).contains("dir/é.txt"))
        let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        try #require(messages.count == 3)
        let assistant = messages[0]
        #expect(assistant["role"] as? String == "assistant")
        let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
        try #require(calls.count == 1)
        #expect(calls[0]["id"] as? String == "call_1")
        #expect(calls[0]["type"] as? String == "function")
        let function = calls[0]["function"] as? [String: Any]
        #expect(function?["name"] as? String == "read")
        #expect((function?["arguments"] as? String).map { Array($0.utf8) } == Array(rawArguments.utf8))
        #expect(assistant["content"] == nil)
        // Reasoned tool turns replay their reasoning; plain chat turns do not.
        #expect(assistant["reasoning_content"] as? String == "why")

        let plain = messages[1]
        #expect(plain["reasoning_content"] == nil)
        #expect(plain["content"] as? String == "hi")

        let result = messages[2]
        #expect(result["role"] as? String == "tool")
        #expect(result["tool_call_id"] as? String == "call_1")
        #expect(result["content"] as? String == "file body")
    }

    @Test func preservesNestedToolSchemaTypesOnTheWire() throws {
        let provider = OpenAIProvider(apiKey: "fixture")
        let tool = ToolDefinition(name: "fixture", description: "Fixture tool", parameters: [
            "type": .string("object"),
            "properties": ["choice": ["enum": [.number(0), .bool(false), .null, .string("0")]]],
        ])
        let request = try provider.makeURLRequest(ChatRequest(model: "fixture", messages: [.user("hi")], tools: [tool]))
        let bytes = try #require(request.httpBody)
        let body = try JSONValue.parse(bytes)
        #expect(body["tools"] == [["type": .string("function"), "function": [
            "name": .string("fixture"), "description": .string("Fixture tool"),
            "parameters": try JSONValue.parse(#"{"type":"object","properties":{"choice":{"enum":[0,false,null,"0"]}}}"#),
        ]]])
    }

    @Test func rejectsNonFiniteNumbersInNestedToolSchemas() throws {
        let provider = OpenAIProvider(baseURL: URL(string: "http://127.0.0.1")!, apiKey: "fixture")
        let schema: JSONValue = ["properties": ["count": ["enum": .array([.number(0), .number(.infinity)])]]]
        let tool = ToolDefinition(name: "fixture", description: "Invalid fixture", parameters: schema)
        let request = ChatRequest(model: "fixture", messages: [.user("hi")], tools: [tool])
        #expect(throws: ProviderError.stream("request body is not valid JSON")) {
            _ = try provider.makeURLRequest(request)
        }
    }

    @Test func carriesOpenAISpeedOnlyWhenFastAndFollowsAChange() throws {
        var provider = OpenAIProvider(baseURL: URL(string: "https://example.com")!, apiKey: "k")
        let request = ChatRequest(model: "m", messages: [.user("hi")])
        func tier() throws -> Any? {
            (try JSONSerialization.jsonObject(with: provider.makeURLRequest(request).httpBody!) as! [String: Any])["service_tier"]
        }
        #expect(try tier() == nil)
        let speed = ServiceTierSetting()
        provider.speed = speed
        #expect(try tier() == nil)
        speed.isFast = true
        #expect(try tier() as? String == "priority")
        speed.isFast = false
        #expect(try tier() == nil)
    }

    @Test func putsSystemPromptFirst() throws {
        let provider = OpenAIProvider(baseURL: URL(string: "https://example.com")!, apiKey: "k")
        let request = ChatRequest(model: "m", systemPrompt: "be brief", messages: [.user("hi")])
        let urlRequest = try provider.makeURLRequest(request)
        let body = try JSONSerialization.jsonObject(with: urlRequest.httpBody!) as! [String: Any]
        let messages = body["messages"] as! [[String: Any]]
        #expect(messages.first?["role"] as? String == "system")
        #expect(messages.first?["content"] as? String == "be brief")
        #expect(messages.last?["role"] as? String == "user")
        #expect(body["stream"] as? Bool == true)
        #expect((body["stream_options"] as? [String: Bool])?["include_usage"] == true)
        #expect(urlRequest.url?.absoluteString == "https://example.com/chat/completions")
    }
}
