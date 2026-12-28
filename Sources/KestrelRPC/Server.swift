import Foundation
import CoreFoundation
import AgentCore
import AgentTools

#if canImport(Darwin)
import Darwin
#endif

// Kestrel's RPC server reads JSONL commands on stdin and writes responses and events on stdout.

/// Serialises every write so responses and events never interleave.
final class Output: @unchecked Sendable {
    private let lock = NSLock()

    func line(_ data: consuming Data) {
        // Append the delimiter without keeping another owner of the encoded bytes.
        var payload = consume data
        payload.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardOutput.write(payload)
    }

    func object(_ record: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else {
            return
        }
        line(data)
    }

    enum Delta: String {
        case text = "text_delta", thinking = "thinking_delta", tool = "toolcall_delta"

        // Keep JSON escaping in Foundation, but avoid sorting and bridging two dictionaries per token.
        func frame(index: Int, value: String) throws -> Data {
            var data = Data(#"{"assistantMessageEvent":{"contentIndex":\#(index),"delta":"#.utf8)
            data.append(try JSONEncoder().encode(value))
            data.append(contentsOf: #","type":"\#(rawValue)"},"type":"message_update"}"#.utf8)
            return data
        }
    }

    func event(_ event: RPCEvent) {
        _ = encode(event)
    }

    func encode(_ record: some Encodable) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(record) else { return false }
        line(data)
        return true
    }
}

struct Server {
    static func allowsScriptShell(_ raw: [String: Any], child: Bool) -> Bool {
        !child && raw["tools"] == nil && HostHooks.flag(raw["enabled"]) == true
            && HostHooks.flag(raw["results"]) == true && HostHooks.flag(raw["scriptShell"]) == true
    }

    let thread: AgentThread
    let transcript: Transcript
    let out: Output
    let bridge: HostToolBridge
    let gate: HostGate
    let hooks: HostHooks
    /// Image describers for `<provider>:<model>` entries (`set_image_describer`).
    let describers: @Sendable ([(provider: String, model: String)]) -> ImageDescriber?
    /// Prompts in the order they came, while the host is asked about each (`set_input_gate`).
    let inputLane = SerialLane()
    let hostCommands = HostCommands()
    /// The system prompt without what the host adds (`set_instructions`).
    let basePrompt: String
    /// What the host adds to it, by section (`set_instructions`).
    let instructions = InstructionSections()
    let providerID: String
    /// The provider as the host names it (`--provider-label`): what models and messages say, and what `set_model` takes.
    let providerLabel: String
    let useAnthropicHelper: Bool
    let allowHostTools: Bool
    let commands: Commands
    let sessionID: String
    let sessionFile: URL?
    /// Continuations' receipts (`Recovery`).
    let recovery: Recovery
    let contextWindow: Int
    let maxOutput: Int
    /// Nil where the provider has no speeds.
    let speed: ServiceTierSetting?
    /// A host's hold at the run's next boundary (`hold_at_boundary`).
    let hold: BoundaryHold
    /// A helper's pause (`--child`); nil for any other launch.
    var pause: ChildMode.Pause? = nil
    /// The tools a helper was asked for and has, as it was asked for them; reported once at start.
    var childTools: [String]? = nil
    /// What the launch itself asks before a tool call (a helper's refusal of long sleeps), ahead of the host's gate.
    var launchGate: ToolGate? = nil
    #if os(macOS) || os(Linux)
    /// Remote MCP servers the host signs in to (`"auth":"host"`): its answers to their credential requests.
    var signIns: HostSignIns? = nil
    #endif

    private let catalogRequests = DispatchGroup()

    func run() {
        defer {
            bridge.failAll("the host disconnected")
            gate.failAll("the host disconnected")
            hooks.failAll()
            #if os(macOS) || os(Linux)
            signIns?.failAll()
            #endif
            // One-shot clients may close stdin immediately after a catalog query.
            _ = catalogRequests.wait(timeout: .now() + 30)
        }
        if let childTools {
            // What a helper's parent checks it has, as a pi helper reports it.
            let report = (try? JSONSerialization.data(withJSONObject: ["shepherdChildTools": childTools]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            out.object(["type": "extension_ui_request", "id": UUID().uuidString.lowercased(), "method": "notify",
                        "message": report, "notifyType": "info"])
        }
        #if compiler(>=6.2) && os(macOS)
        if #available(macOS 26.0, *), let input = fdopen(STDIN_FILENO, "r") {
            readCommands(input)
            return
        }
        #endif
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            handle(Data(trimmed.utf8))
        }
    }

    #if compiler(>=6.2) && os(macOS)
    @available(macOS 26.0, *)
    private func readCommands(_ input: UnsafeMutablePointer<FILE>) {
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer {
            free(buffer)
            fclose(input)
        }
        while true {
            let count = getline(&buffer, &capacity, input)
            guard count > 0, let line = buffer else { break }
            defer {
                // One large attachment must not pin that much space while idle.
                if capacity > 1024 * 1024 {
                    free(buffer)
                    buffer = nil
                    capacity = 0
                }
            }
            var end = count
            if line[end - 1] == 10 {
                end -= 1
                if end > 0 && line[end - 1] == 13 { end -= 1 }
            }
            guard end > 0 else { continue }
            let bytes = UnsafeRawBufferPointer(start: line, count: end)
            // Pass typical JSONL records straight to the parser, but don't
            // let Foundation interpret a UTF-16/32 record as if it were UTF-8.
            if end >= 2, bytes[0] == 123, bytes[1] != 0, bytes[end - 1] == 125 {
                do {
                    _ = try UTF8Span(validating: Span<UInt8>(_unsafeBytes: bytes))
                    handle(Data(bytes))
                    continue
                } catch {
                    // Keep the same replacement decoding as readLine().
                }
            }
            let trimmed = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { handle(Data(trimmed.utf8)) }
        }
    }
    #endif

    private func handle(_ data: Data) {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            respond(id: nil, command: "unknown", success: false, error: "not a JSON object")
            return
        }
        let id = raw["id"] as? String
        let type = raw["type"] as? String
        let command: RPCCommand
        switch type {
        case "fork_session":
            let state = thread.snapshot()
            guard !state.isStreaming, !state.isCompacting, let file = state.sessionFile,
                  let target = raw["sessionId"] as? String else {
                respond(id: id, command: "fork_session", success: false, error: "Requires an idle saved session and a new sessionId")
                return
            }
            do {
                let point: Int
                if let value = raw["throughRecord"] {
                    guard let n = value as? Int, String(describing: value) == String(n), value is NSNumber,
                          CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() else { throw SessionStore.Failure.invalidForkPoint }
                    point = n
                } else { point = try SessionStore.read(at: file).recordCount }
                let whole = raw["throughRecord"] == nil
                let branch = try SessionStore.fork(from: file, through: point, to: file.deletingLastPathComponent(), id: target)
                // A fork of the whole session shows the same thread. One cut at a record gets its transcript from the
                // messages it kept, the first time it is opened.
                if whole { transcript.copy(to: branch.url.deletingPathExtension().appendingPathExtension(Transcript.fileExtension)) }
                respond(id: id, command: "fork_session", data: ["sessionId": target, "recordCount": branch.initial.recordCount])
            } catch {
                respond(id: id, command: "fork_session", success: false, error: error.localizedDescription)
            }
            return
        case "hold_at_boundary":
            // While on, a run holds before its next model request at a boundary another harness can continue from, and
            // says so (`boundary_held`); off lets a held run go on.
            hold.set(HostHooks.flag(raw["enabled"]) ?? true)
            respond(id: id, command: "hold_at_boundary", data: ["holding": hold.isHolding])
            return
        case "get_restart_recovery":
            respond(id: id, command: "get_restart_recovery",
                    data: Recovery.restartState(thread: thread, transcript: transcript, recovery: recovery, sessionID: sessionID))
            return
        case "recover_checkpoint", "resume_session":
            continueTurn(raw, id: id, command: type ?? "")
            return
        case "get_recovery_operation":
            respond(id: id, command: "get_recovery_operation",
                    data: ["receipt": recovery.receipt(raw["operationID"] as? String ?? "") ?? NSNull()])
            return
        case "get_capabilities":
            respond(id: id, command: "get_capabilities", data: [
                "engine": "kestrel", "protocolVersion": 1, "provider": providerLabel,
                "forkSession": thread.snapshot().sessionFile != nil,
                "sessionFormat": "harness-session", "providerChange": "relaunch",
                "tools": thread.currentTools().map(\.name),
                "codemodeHostTools": thread.currentTools().contains { $0 is CodemodeTool },
                "hostTools": allowHostTools, "hostToolBlocks": true, "hostToolCancel": true, "toolGate": true, "toolResultGate": true,
                "settleGate": true, "inputGate": true, "customMessages": true, "contextMessages": true, "complete": true, "hostCommands": true, "hiddenTools": true, "contextTrim": true, "compaction": true, "imageDescriber": true, "instructions": true, "commands": true, "promptImages": true, "systemPromptFile": true,
                "checkpointRecovery": true, "restartRecovery": true, "holdAtBoundary": true, "seedHistory": true, "readOnly": true, "child": pause != nil,
                "mcpHostSignIn": true,
                "auth": providerID == "openai" ? "chatgpt" : providerID == "gemini" ? "google-cloud" : useAnthropicHelper ? "credential-helper" : "api-key"
            ])
            return
        case "steer":
            let text = commands.expand(raw["message"] as? String ?? "")
            let accepted = thread.steer(text)
            respond(id: id, command: "steer", success: accepted, error: accepted ? nil : "no run in flight")
            return
        case "follow_up":
            let text = commands.expand(raw["message"] as? String ?? "")
            let accepted = thread.enqueue(text)
            respond(id: id, command: "follow_up", success: accepted, error: accepted ? nil : "no run in flight")
            return
        case "clear_queue":
            thread.clearQueue()
            respond(id: id, command: "clear_queue")
            return
        case "set_tool_gate":
            // On for the named tools, or for every tool when none are named; off asks nothing.
            // `results`: the host also hears what each of those calls returned, and may change what the model reads.
            let on = (raw["enabled"] as? NSNumber)?.boolValue ?? true
            let names = raw["tools"] as? [String]
            let review = HostHooks.flag(raw["results"]) == true ? hooks.review(names: names.map(Set.init)) : nil
            var hostGate = on ? gate.gate(tools: names, review: review) : nil
            // Never infer access from a partial gate or a host that only asked for hooks.
            hostGate?.allowsScriptShell = Self.allowsScriptShell(raw, child: childTools != nil)
            thread.setToolGate(ToolGate.chain(launchGate, hostGate))
            respond(id: id, command: "set_tool_gate")
            return
        case "set_settle_gate":
            // Each run asks the host before it settles, and may carry on with what it says.
            thread.setSettleGate(HostHooks.flag(raw["enabled"]) == false ? nil : hooks.settleGate())
            respond(id: id, command: "set_settle_gate")
            return
        case "set_input_gate":
            hooks.asksAboutInput = HostHooks.flag(raw["enabled"]) ?? true
            respond(id: id, command: "set_input_gate")
            return
        case "tool_result_response", "settle_gate_response", "input_gate_response":
            hooks.respond(id: id ?? "", raw)
            return
        case "mcp_credential_response":
            #if os(macOS) || os(Linux)
            signIns?.respond(id: id ?? "", raw)
            #endif
            return
        case "set_context_trim":
            // Trim old tool output from the next run on; `limits` is "clip,trigger,target,keep,gap".
            if HostHooks.flag(raw["enabled"]) == false { thread.setContextTrim(nil) }
            else {
                let limits = (raw["limits"] as? String).map(ContextTrim.Limits.init) ?? ContextTrim.Limits()
                thread.setContextTrim(ContextTrim(limits: limits, file: ContextTrim.file(beside: sessionFile)))
            }
            respond(id: id, command: "set_context_trim")
            return
        case "set_compaction":
            // Compact once the context holds `percent` of the window (`window` when the host knows it), from the next run.
            let window = (raw["contextWindow"] as? Int).flatMap { $0 > 0 ? $0 : nil } ?? contextWindow
            let percent = (raw["percent"] as? Int).flatMap { (10...95).contains($0) ? $0 : nil } ?? 75
            thread.setContext(window: window, compaction: CompactionPolicy(thresholdTokens: window * percent / 100, keepRecentMessages: 4))
            respond(id: id, command: "set_compaction")
            return
        case "set_image_describer":
            // `candidates`: `{provider, model}` each, tried in order; none sends pictures as they are.
            let wanted = (raw["candidates"] as? [[String: Any]] ?? []).compactMap { entry -> (provider: String, model: String)? in
                guard let provider = entry["provider"] as? String, let model = entry["model"] as? String, !provider.isEmpty, !model.isEmpty else { return nil }
                return (provider, model)
            }
            thread.setImageDescriber(describers(wanted))
            respond(id: id, command: "set_image_describer")
            return
        case "set_hidden_tools":
            thread.setHiddenTools(Set(raw["names"] as? [String] ?? []))
            respond(id: id, command: "set_hidden_tools")
            return
        case "register_commands":
            hostCommands.set(raw["commands"] as? [[String: Any]] ?? [])
            respond(id: id, command: "register_commands")
            return
        case "custom_message":
            guard let message = HostHooks.message(raw) else {
                respond(id: id, command: "custom_message", success: false, error: "customType and content are required")
                return
            }
            // `deliverAs` while a run is in flight: `steer` (the default), `context` (never asks for a turn) or `followUp`.
            guard let delivery = HostMessageDelivery(rawValue: raw["deliverAs"] as? String ?? HostMessageDelivery.steer.rawValue) else {
                respond(id: id, command: "custom_message", success: false, error: "deliverAs takes steer, context or followUp")
                return
            }
            let disposition = post(message, triggerTurn: HostHooks.flag(raw["triggerTurn"]) ?? false, deliverAs: delivery)
            respond(id: id, command: "custom_message", data: ["disposition": disposition])
            return
        case "complete":
            // One reply from the thread's model, outside the conversation: for a title or a short summary.
            guard let prompt = raw["prompt"] as? String, !prompt.isEmpty else {
                respond(id: id, command: "complete", success: false, error: "prompt is required")
                return
            }
            let system = raw["systemPrompt"] as? String ?? ""
            let model = raw["model"] as? String
            // `tools` the model may answer through: `{name, description, parameters}`; the calls come back, none run.
            let tools = (raw["tools"] as? [[String: Any]] ?? []).compactMap { tool -> ToolDefinition? in
                guard let name = tool["name"] as? String, !name.isEmpty else { return nil }
                return ToolDefinition(name: name, description: tool["description"] as? String ?? "",
                                      parameters: tool["parameters"].flatMap(HostHooks.jsonValue) ?? .object(["type": .string("object")]))
            }
            Task {
                do {
                    let turn = try await thread.complete(prompt: prompt, systemPrompt: system, model: model, tools: tools)
                    let calls: [[String: Any]] = turn.toolCalls.map { call in
                        ["name": call.name, "arguments": (try? call.parsedArguments()).map(jsonObject) ?? [String: Any]()]
                    }
                    respond(id: id, command: "complete", data: ["text": turn.text.trimmingCharacters(in: .whitespacesAndNewlines), "toolCalls": calls])
                } catch {
                    respond(id: id, command: "complete", success: false, error: "\(error)")
                }
            }
            return
        case "tool_gate_response":
            let arguments = raw["arguments"].flatMap { value -> JSONValue? in
                guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
                return try? JSONDecoder().decode(JSONValue.self, from: data)
            }
            gate.respond(id: id ?? "", action: raw["action"] as? String ?? "deny", reason: raw["reason"] as? String, arguments: arguments)
            return
        case "context_message":
            // `custom_message` with `deliverAs: "context"`, hidden unless `display` (as 0.1.13 named it): context the model
            // reads from then on without a turn, as pi's `sendMessage` without `triggerTurn`.
            guard let text = raw["content"] as? String, !text.isEmpty else {
                respond(id: id, command: "context_message", success: false, error: "content must be non-empty text")
                return
            }
            let message = HostMessage(customType: raw["customType"] as? String ?? "context", content: text,
                                      display: HostHooks.flag(raw["display"]) ?? false, details: raw["details"].flatMap(HostHooks.jsonValue))
            let disposition = post(message, deliverAs: .context)
            respond(id: id, command: "context_message", data: ["delivery": disposition == "queued" ? "queued" : "added"])
            return
        case "set_instructions":
            // What the host adds to the system prompt, for the runs that start after this. Each `section` (one unnamed by
            // default) replaces only itself, so the host's parts (a Project's live context, a goal) never overwrite each other.
            let text = (raw["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let added = instructions.set(raw["section"] as? String ?? "", text)
            thread.setSystemPrompt(added.isEmpty ? basePrompt : basePrompt + "\n\n" + added)
            respond(id: id, command: "set_instructions")
            return
        case "tool_response":
            // Reuse the validated object; host results can be large.
            let flag = raw["isError"] as? NSNumber
            // NSNumber also represents JSON numbers. Only a Boolean sets this flag.
            let isError = flag.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            let content = toolResponseContent(raw["content"])
            command = .toolResponse(id: id ?? "", content: content.text, isError: isError, images: content.images)
        case "tool_output":
            command = .toolChunk(id: id ?? "", chunk: raw["chunk"] as? String ?? "")
        default:
            do {
                command = try JSONDecoder().decode(RPCCommand.self, from: data)
            } catch {
                respond(id: id, command: type ?? "unknown", success: false, error: "unreadable command")
                return
            }
        }

        if case .prompt = command, hooks.asksAboutInput {
            // The host hears each prompt before Kestrel takes it, in the order they came.
            inputLane.run { await gatedPrompt(command, id: id) }
            return
        }
        execute(command, id: id)
    }

    /// A prompt once the host has had its say (`input_gate_request`): `{action: "handled"}` takes it no further,
    /// `{text?}` replaces what it says, and `messages` are shown and, when the model reads them, go before it.
    private func gatedPrompt(_ command: RPCCommand, id: String?) async {
        guard case .prompt(let typed, let behavior, let images) = command else { return }
        let answer = await hooks.ask("input_gate", ["text": typed, "streamingBehavior": behavior?.rawValue ?? NSNull(),
                                                    "images": images?.count ?? 0, "isStreaming": thread.isRunning])
        let messages = HostHooks.messages(answer?["messages"])
        if answer?["action"] as? String == "handled" {
            for message in messages { show(message) }
            respond(id: id, command: "prompt", data: ["disposition": "handled"])
            return
        }
        for message in messages { _ = post(message) }
        execute(.prompt(message: answer?["text"] as? String ?? typed, streamingBehavior: behavior, images: images), id: id)
    }

    /// A host message: shown, added to the conversation, or the start of a run (`AgentThread.post`). Returns which.
    @discardableResult
    private func post(_ message: HostMessage, triggerTurn: Bool = false, deliverAs: HostMessageDelivery = .steer) -> String {
        switch thread.post(message, triggerTurn: triggerTurn, deliverAs: deliverAs) {
        case .shown:
            show(message)
            return "shown"
        case .appended:
            show(message)
            return "appended"
        case .queued:
            return "queued"
        case .started(let stream):
            run(stream)
            return "started"
        }
    }

    /// Writes a host message to the transcript and tells the host, as pi's custom messages are.
    private func show(_ message: HostMessage) {
        let record = Transcript.custom(message, at: transcript.stamp())
        transcript.append(record)
        out.object(["type": "message_start", "message": record])
        out.object(["type": "message_end", "message": record])
    }

    private func execute(_ command: RPCCommand, id: String?) {
        switch command {
        case .prompt(let typed, let behavior, let images):
            // A helper's parent pauses it before its next model request, or lets it go on, whatever it is doing.
            if let pause, typed == ChildMode.pauseCommand || typed == ChildMode.continueCommand {
                if typed == ChildMode.pauseCommand { pause.pause() } else { pause.resume() }
                respond(id: id, command: "prompt", data: ["disposition": "command"])
                return
            }
            let message = commands.expand(typed)
            let attachments = (images ?? []).map {
                ImageAttachment(data: $0.data, mimeType: $0.mimeType)
            }
            // An in-flight prompt must specify how the host wants it queued.
            if thread.isRunning {
                if !attachments.isEmpty {
                    respond(id: id, command: "prompt", success: false,
                            error: "images cannot be steered into a run that is already going")
                    return
                }
                switch behavior {
                case .steer:
                    let accepted = thread.steer(message)
                    respond(id: id, command: "prompt", success: accepted,
                            data: accepted ? ["disposition": "steered"] : nil,
                            error: accepted ? nil : "no run in flight")
                case .followUp:
                    let accepted = thread.enqueue(message)
                    respond(id: id, command: "prompt", success: accepted,
                            data: accepted ? ["disposition": "queued"] : nil,
                            error: accepted ? nil : "no run in flight")
                case nil:
                    respond(id: id, command: "prompt", success: false,
                            error: "a run is in flight; pass streamingBehavior to steer or queue")
                }
                return
            }
            respond(id: id, command: "prompt", data: ["disposition": "started"])
            runPrompt(message, images: attachments)
        case .abort:
            thread.abort()
            hold.releaseAll()
            // A paused run is held before its next request; it ends instead.
            pause?.resume()
            // A host tool may still be waiting for its answer; release it so the
            // run can settle instead of sitting until the timeout.
            bridge.failAll("the run was aborted", notify: "aborted")
            gate.failAll("the run was aborted")
            hooks.failAll()
            respond(id: id, command: "abort")
        case .getState:
            respond(id: id, command: "get_state", data: stateData())
        case .getMessages:
            out.line(transcript.response(id: id))
        case .getSessionStats:
            respond(id: id, command: "get_session_stats", data: statsData())
        case .getAvailableThinkingLevels:
            var levels = ["off"]
            if providerID == "openai" {
                let metadata = Self.openAIThinkingMetadata(for: thread.snapshot().model)
                levels = (metadata.supportsOff ? ["off"] : []) + metadata.levels
            }
            else if providerID == "anthropic" { levels += ["low", "medium", "high", "max"] }
            else if providerID == "deepseek" { levels += ModelCatalog.thinkingLevels(for: thread.snapshot().model) }
            respond(id: id, command: "get_available_thinking_levels", data: ["levels": levels])
        case .setModel(let provider, let modelId):
            guard provider == providerID || provider == providerLabel, !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                respond(id: id, command: "set_model", success: false, error: "Select a model on \(providerLabel); relaunch to change provider")
                return
            }
            thread.setModel(modelId)
            respond(id: id, command: "set_model", data: modelObject(modelId))
        case .setThinkingLevel(let level):
            thread.setThinkingLevel(level)
            respond(id: id, command: "set_thinking_level")
        case .setServiceTier(let tier):
            guard let speed else {
                respond(id: id, command: "set_service_tier", success: false, error: "\(providerLabel) has no speeds")
                return
            }
            guard ServiceTierSetting.tiers.contains(tier) else {
                respond(id: id, command: "set_service_tier", success: false, error: "Speed must be standard or fast")
                return
            }
            speed.isFast = tier == "fast"
            respond(id: id, command: "set_service_tier", data: ["serviceTier": speed.tier])
        case .compact(let instructions):
            Task {
                out.event(.compactionStart(reason: "manual"))
                do {
                    let outcome = try await thread.compact(instructions: instructions)
                    let result: JSONValue = .object([
                        "summary": .string(outcome.summary),
                        "tokensBefore": .number(Double(outcome.tokensBefore)),
                        "estimatedTokensAfter": .number(Double(outcome.estimatedTokensAfter)),
                    ])
                    let kept = AgentThread.summary(of: thread.messages())
                    transcript.append(Transcript.compactionSummary(kept.summary, tokensBefore: outcome.tokensBefore,
                                                                   keptMessages: kept.kept, at: transcript.stamp()))
                    out.event(.compactionEnd(reason: "manual", result: result, aborted: false, willRetry: false, errorMessage: nil))
                    for message in outcome.context { show(message) }
                    respond(
                        id: id, command: "compact",
                        data: [
                            "summary": outcome.summary,
                            "tokensBefore": outcome.tokensBefore,
                            "estimatedTokensAfter": outcome.estimatedTokensAfter,
                        ]
                    )
                } catch {
                    out.event(.compactionEnd(reason: "manual", result: nil, aborted: false, willRetry: false, errorMessage: "\(error)"))
                    respond(id: id, command: "compact", success: false, error: "\(error)")
                }
            }
        case .getAvailableModels:
            #if os(macOS)
            if providerID == "openai" {
                catalogRequests.enter()
                Task {
                    defer { catalogRequests.leave() }
                    do {
                        let models = try await ChatGPTAccount().models().map { item in
                            var model = modelObject(item.slug)
                            model["name"] = item.displayName
                            return model
                        }
                        respond(id: id, command: "get_available_models", data: ["models": models])
                    } catch { respond(id: id, command: "get_available_models", success: false, error: "Cannot load ChatGPT models. Check kestrel login openai.") }
                }
                return
            }
            if providerID == "opencode-go" {
                catalogRequests.enter()
                Task {
                    defer { catalogRequests.leave() }
                    let route = try? ProviderRoute(name: providerID, base: nil, key: nil, environment: [:])
                    var ids = (try? await route?.availableIDs()) ?? []
                    let current = thread.snapshot().model
                    if !ids.contains(current) { ids.insert(current, at: 0) }
                    respond(id: id, command: "get_available_models", data: ["models": ids.map(modelObject)])
                }
                return
            }
            if providerID == "anthropic", useAnthropicHelper, let helper = AnthropicCredentialHelper.installed() {
                catalogRequests.enter()
                Task {
                    defer { catalogRequests.leave() }
                    // The thread's own model stays offered when the list can't be read.
                    let listed = (try? await helper.models()) ?? []
                    var models = listed.map { item in
                        var model = modelObject(item.id)
                        model["name"] = item.displayName ?? item.id
                        return model
                    }
                    let current = thread.snapshot().model
                    if !listed.contains(where: { $0.id == current }) { models.insert(modelObject(current), at: 0) }
                    respond(id: id, command: "get_available_models", data: ["models": models])
                }
                return
            }
            #endif
            let models = providerID == "deepseek" ? ModelCatalog.known.map(modelObject) : [modelObject(thread.snapshot().model)]
            respond(id: id, command: "get_available_models", data: ["models": models])
        case .setAutoCompaction(let enabled):
            thread.setAutoCompaction(enabled)
            respond(id: id, command: "set_auto_compaction")
        case .getCommands:
            respond(id: id, command: "get_commands", data: ["commands": commands.listing + hostCommands.listing])
        case .registerTools(let tools):
            guard allowHostTools else {
                respond(id: id, command: "register_tools", success: false, error: "Tools disabled for this launch")
                return
            }
            let existing = Set(thread.currentTools().map(\.name))
            var names = existing
            let duplicates = tools.map(\.name).filter { !names.insert($0).inserted }
            guard duplicates.isEmpty else {
                respond(
                    id: id, command: "register_tools", success: false,
                    error: "already registered: \(duplicates.joined(separator: ", "))"
                )
                return
            }
            guard tools.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                respond(id: id, command: "register_tools", success: false, error: "Tool names must not be empty")
                return
            }
            let hostTools = tools.map { HostTool($0, bridge: bridge) }
            let approved = zip(tools, hostTools).filter { $0.0.codemode == true }
            let worker = thread.currentTools().compactMap { $0 as? CodemodeTool }.first
            let reserved = ["shell", "codemode", "read", "edit", "write", "search", "read_output", "then", "__proto__"]
            guard approved.isEmpty || (worker != nil && approved.allSatisfy({
                !reserved.contains($0.0.name) && $0.0.name.wholeMatch(of: /[a-zA-Z_][a-zA-Z_0-9]{0,63}/) != nil
            })) else {
                respond(id: id, command: "register_tools", success: false, error: "unsafe or unavailable Codemode registration")
                return
            }
            thread.addTools(hostTools, replacing: worker?.includingHostTools(approved.map { $0.1 }))
            respond(id: id, command: "register_tools", data: ["registered": hostTools.count])
        case .toolResponse(let responseID, let content, let isError, let images):
            bridge.resume(id: responseID, content: content, isError: isError,
                          images: images.map { ImageAttachment(data: $0.data, mimeType: $0.mimeType) })
            respond(id: id, command: "tool_response")
        case .toolChunk(let chunkID, let text):
            bridge.chunk(id: chunkID, text: text)
            respond(id: id, command: "tool_output")
        case .unknown(let type):
            respond(id: id, command: type, success: false, error: "unsupported command: \(type)")
        }
    }

    // MARK: - Running a prompt

    private func runPrompt(_ text: String, images: [ImageAttachment] = []) {
        // Claim the run before returning: a second prompt arriving before the
        // consuming task starts would otherwise see an idle thread and be
        // acknowledged, then dropped by the thread's own guard.
        let stream = thread.send(text, images: images)
        transcript.promiseUser()
        run(stream)
    }

    // MARK: - Continuing a turn

    /// `recover_checkpoint` (a failure's Continue) and `resume_session` (after a restart, or a hand-off from another
    /// harness): the continuation the token names runs once, its receipt saved first. The same operation asked again
    /// answers with its receipt and runs nothing; under another token it is refused.
    private func continueTurn(_ raw: [String: Any], id: String?, command: String) {
        func refuse(_ reason: String) { respond(id: id, command: command, success: false, error: reason) }
        let operation = (raw["operationID"] as? String ?? "").lowercased(), token = raw["token"] as? String ?? ""
        guard !operation.isEmpty, !token.isEmpty else { return refuse("recovery_invalid") }
        if let previous = recovery.receipt(operation) {
            guard previous["token"] as? String == token else { return refuse("recovery_operation_conflict") }
            return respond(id: id, command: command, success: previous["state"] as? String != "refused", data: previous)
        }
        let restart = command == "resume_session"
        let checkpoint = restart
            ? Recovery.restartState(thread: thread, transcript: transcript, recovery: recovery, sessionID: sessionID)
            : Recovery.failureState(thread: thread, transcript: transcript, recovery: recovery, sessionID: sessionID)
        guard let point = checkpoint["checkpoint"] as? [String: Any], point["token"] as? String == token else {
            let refusal = checkpoint["refusal"] as? String ?? "recovery_stale"
            if refusal == "recovery_busy" {
                // A definite refusal the host may read back and try again after.
                try? recovery.record(["operationID": operation, "token": token, "sessionID": sessionID, "state": "refused", "error": refusal])
            }
            return refuse(refusal)
        }
        let count = transcript.position.count
        var receipt: [String: Any] = ["operationID": operation, "token": token, "sessionID": sessionID, "state": "accepted",
                                      "kind": restart ? "restart" : "failure", "transcriptCount": count]
        if let failed = point["failedEntryID"] { receipt["failedEntryID"] = failed }
        if let leaf = point["leafID"] { receipt["leafID"] = leaf }
        // Written before the run can call a model: a crash from here on reads as an unknown outcome, never a reason to run again.
        do { try recovery.record(receipt) } catch { return refuse("recovery_unavailable") }
        let stream = thread.resume()
        respond(id: id, command: command, data: receipt)
        let recovery = recovery
        run(stream) { _ in recovery.settle(operation) }
    }

    /// Streams a run to the host as its events come: the events of `stream` as pi's RPC names them, each message saved in
    /// the transcript. `settled` runs once it ends, with whether it was stopped.
    private func run(_ stream: AsyncStream<ThreadEvent>, settled: (@Sendable (Bool) -> Void)? = nil) {
        out.object(["type": "agent_start"])
        out.object(["type": "turn_start"])

        Task {
            // The assistant message being streamed: when it started, what has arrived, and where each block sits in
            // its content (thinking, then text, then the calls), which is the order the finished message has.
            var open: (time: Double, thinking: String, text: String, thinkingIndex: Int?, textIndex: Int?, blocks: Int)?
            var lastAssistant: [String: Any]?
            var toolNames: [String: String] = [:]
            var lastContextTokens = 0
            var turnAssistant: [String: Any]?
            var toolResults: [[String: Any]] = []
            var decodedArguments: [String: (raw: String, parsed: JSONValue?)] = [:]
            var compacted: (summary: String, kept: Int)?

            func arguments(for call: ToolCall) -> JSONValue? {
                // Stream completion, the assistant message and tool start all expose the same arguments.
                if let cached = decodedArguments[call.id], cached.raw.utf8.elementsEqual(call.arguments.utf8) {
                    return cached.parsed
                }
                let parsed = try? call.parsedArguments()
                decodedArguments[call.id] = (call.arguments, parsed)
                return parsed
            }

            // A turn ends when the next assistant message starts, or when the
            // run ends. Emitting it lazily is what gives one turn_end per model
            // request instead of one per run.
            func closeTurn() {
                guard turnAssistant != nil || !toolResults.isEmpty else { return }
                out.object(["type": "turn_end", "message": turnAssistant ?? NSNull(), "toolResults": toolResults])
                turnAssistant = nil
                toolResults = []
            }

            func assistant(_ time: Double, thinking: String?, text: String, calls: [ToolCall] = [], stopReason: String,
                           errorMessage: String? = nil, usage: Usage? = nil) -> [String: Any] {
                let model = thread.snapshot().model
                return Transcript.assistant(
                    thinking: thinking, text: text, calls: calls, stopReason: stopReason, errorMessage: errorMessage,
                    usage: usage, cost: usage.flatMap { Pricing.cost(for: $0, model: model) }, api: api,
                    provider: providerLabel, model: model, at: time, arguments: arguments(for:))
            }

            func openMessage() {
                guard open == nil else { return }
                if turnAssistant != nil {
                    closeTurn()
                    out.object(["type": "turn_start"])
                }
                let time = transcript.stamp()
                open = (time, "", "", nil, nil, 0)
                out.object(["type": "message_start", "message": assistant(time, thinking: nil, text: "", stopReason: "stop")])
            }

            func update(_ event: [String: Any]) {
                out.object(["type": "message_update", "assistantMessageEvent": event])
            }

            /// Ends the open message, or one that never streamed, and saves it.
            func endMessage(_ message: (Double) -> [String: Any]) {
                if open == nil { openMessage() }
                let ended = message(open!.time)
                open = nil
                transcript.append(ended)
                out.object(["type": "message_end", "message": ended])
                turnAssistant = ended
                lastAssistant = ended
            }

            for await event in stream {
                switch event {
                case .runStarted, .turnStarted:
                    break
                case .userMessage(let message):
                    let time = transcript.stamp()
                    let user: [String: Any]
                    switch message {
                    case .userImages(let text, let images): user = Transcript.user(text, images: images, at: time)
                    case .user(let text): user = Transcript.user(text, at: time)
                    default: continue
                    }
                    closeTurn()
                    transcript.append(user)
                    out.object(["type": "message_start", "message": user])
                    out.object(["type": "message_end", "message": user])
                case .hostMessage(let message):
                    closeTurn()
                    show(message)
                case .textDelta(let delta):
                    openMessage()
                    if open!.textIndex == nil {
                        open!.textIndex = open!.blocks
                        open!.blocks += 1
                        update(["type": "text_start", "contentIndex": open!.textIndex!])
                    }
                    open!.text += delta
                    if let data = try? Output.Delta.text.frame(index: open!.textIndex!, value: delta) { out.line(data) }
                case .reasoningDelta(let delta):
                    openMessage()
                    if open!.thinkingIndex == nil {
                        open!.thinkingIndex = open!.blocks
                        open!.blocks += 1
                        update(["type": "thinking_start", "contentIndex": open!.thinkingIndex!])
                    }
                    open!.thinking += delta
                    if let data = try? Output.Delta.thinking.frame(index: open!.thinkingIndex!, value: delta) { out.line(data) }
                case .toolCallStarted(let index, let id, let name):
                    openMessage()
                    update(["type": "toolcall_start", "contentIndex": open!.blocks + index, "id": id, "toolName": name])
                case .toolCallDelta(let index, let fragment):
                    openMessage()
                    if let data = try? Output.Delta.tool.frame(index: open!.blocks + index, value: fragment) { out.line(data) }
                case .toolCallFinished(let index, let call):
                    openMessage()
                    update(["type": "toolcall_end", "contentIndex": open!.blocks + index,
                            "toolCall": ["type": "toolCall", "id": call.id, "name": call.name,
                                         "arguments": arguments(for: call).map(jsonObject) ?? [String: Any]()]])
                case .assistantMessage(let turn, let usage):
                    if let usage { lastContextTokens = usage.inputTokens }
                    openMessage()
                    if let usage {
                        out.object(["type": "message_update", "usage": Transcript.usage(usage, cost: nil),
                                    "assistantMessageEvent": ["type": "done", "reason": turn.finishReason.rawValue]])
                    }
                    endMessage { time in
                        assistant(time, thinking: turn.reasoning, text: turn.text, calls: turn.toolCalls,
                                  stopReason: turn.finishReason.rpcStopReason, usage: usage)
                    }
                case .toolStarted(let call):
                    toolNames[call.id] = call.name
                    out.object(["type": "tool_execution_start", "toolCallId": call.id, "toolName": call.name,
                                "args": arguments(for: call).map(jsonObject) ?? NSNull()])
                case .toolOutput(let callID, let chunk):
                    // A host draws this while the call runs; the final result
                    // still arrives with tool_execution_end.
                    out.object(["type": "tool_execution_update", "toolCallId": callID, "toolName": toolNames[callID] ?? "",
                                "args": NSNull(), "partialResult": ["content": [Transcript.text(chunk)]]])
                case .toolFinished(let message):
                    decodedArguments.removeValue(forKey: message.callID)
                    out.object(["type": "tool_execution_end", "toolCallId": message.callID, "toolName": message.name,
                                "result": ["content": Transcript.toolResult(message, at: 0)["content"] ?? []], "isError": message.isError])
                    let result = Transcript.toolResult(message, at: transcript.stamp())
                    toolResults.append(result)
                    transcript.append(result)
                    out.object(["type": "message_start", "message": result])
                    out.object(["type": "message_end", "message": result])
                case .compactionStarted:
                    out.event(.compactionStart(reason: "auto"))
                case .compacted(let summary, let kept):
                    compacted = (summary, kept)
                case .boundary:
                    hold.pass()
                case .compactionFinished(let tokensAfter):
                    let summary = compacted?.summary ?? ""
                    transcript.append(Transcript.compactionSummary(summary, tokensBefore: lastContextTokens,
                                                                   keptMessages: compacted?.kept, at: transcript.stamp()))
                    compacted = nil
                    out.event(.compactionEnd(
                        reason: "auto",
                        result: .object([
                            "summary": .string(summary),
                            "tokensBefore": .number(Double(lastContextTokens)),
                            "estimatedTokensAfter": .number(Double(tokensAfter))
                        ]),
                        aborted: false,
                        willRetry: false,
                        errorMessage: nil
                    ))
                case .runFinished(let result):
                    decodedArguments.removeAll()
                    // What had streamed when the run stopped or failed is the reply the thread keeps.
                    let partial = open
                    if result.failure == .cancelled {
                        if partial != nil {
                            endMessage { assistant($0, thinking: partial!.thinking, text: partial!.text, stopReason: "aborted") }
                        }
                    } else if let failure = result.failure {
                        openMessage()
                        update(["type": "error", "error": failure.message])
                        endMessage {
                            assistant($0, thinking: partial?.thinking, text: partial?.text ?? "", stopReason: "error",
                                      errorMessage: failure.message)
                        }
                    }
                    closeTurn()
                case .queueChanged(let steering, let followUp):
                    out.event(.queueUpdate(steering: steering, followUp: followUp))
                case .settled(let aborted):
                    transcript.settlePromises()
                    out.object(["type": "agent_end", "messages": lastAssistant.map { [$0] } ?? []])
                    out.event(.agentSettled(aborted: aborted))
                    settled?(aborted)
                case .failed:
                    break
                case .sessionWriteFailed(let message):
                    FileHandle.standardError.write(Data("harness-rpc: session write failed: \(message)\n".utf8))
                }
            }
        }
    }

    // MARK: - Payloads

    /// The wire API this launch's provider speaks, as hosts name it.
    private var api: String {
        if providerID == "openai" { return "openai-responses" }
        if providerID == "anthropic", useAnthropicHelper { return "anthropic-messages" }
        return "openai-completions"
    }

    private func modelObject(_ id: String) -> [String: Any] {
        if providerID == "deepseek", let info = ModelCatalog.model(id: id) { return modelObject(info) }
        var object: [String: Any] = ["id": id, "provider": providerLabel, "name": id, "reasoning": false,
                                     "api": "openai-completions", "contextWindow": contextWindow, "maxTokens": maxOutput]
        if providerID == "anthropic", useAnthropicHelper {
            object["api"] = "anthropic-messages"
            object["reasoning"] = true
            object["thinkingLevels"] = ["low", "medium", "high", "max"]
            object["thinkingLevelMap"] = Self.levelMap(["low", "medium", "high", "max"])
            object["input"] = ["text", "image"]
        }
        if providerID == "openai" {
            object["api"] = "openai-responses"
            object["reasoning"] = true
            let metadata = Self.openAIThinkingMetadata(for: id)
            object["thinkingLevels"] = metadata.levels
            object["thinkingLevelMap"] = Self.levelMap(metadata.levels, supportsOff: metadata.supportsOff)
            object["input"] = ["text", "image"]
        }
        return object
    }

    static func openAIThinkingMetadata(for model: String) -> (levels: [String], supportsOff: Bool) {
        #if os(macOS)
        if let levels = OpenAIResponsesProvider.supportedThinkingLevels(for: model) {
            return (levels, false)
        }
        #endif
        return (["low", "medium", "high", "max"], true)
    }

    // Explicit null disables levels for clients that assume absent entries are supported.
    static func levelMap(_ levels: [String], supportsOff: Bool = true) -> [String: Any] {
        var map: [String: Any] = ["off": supportsOff ? "off" : NSNull()]
        for level in ["minimal", "low", "medium", "high", "xhigh", "max"] {
            if levels.contains(level) { map[level] = level } else { map[level] = NSNull() }
        }
        return map
    }

    /// Encodes a catalog entry for the host.
    private func modelObject(_ info: ModelInfo) -> [String: Any] {
        var object: [String: Any] = [
            "id": info.id,
            "name": info.name,
            "api": "openai-completions",
            "reasoning": info.supportsThinking,
            "input": info.supportsImages ? ["text", "image"] : ["text"],
            "thinkingLevelMap": Self.levelMap(info.thinkingLevels),
            "provider": providerLabel,
            "contextWindow": info.contextWindow,
            "maxTokens": info.maxOutputTokens,
        ]
        if info.supportsThinking, !info.thinkingLevels.isEmpty {
            object["thinkingLevels"] = info.thinkingLevels
        }
        return object
    }

    /// Encode tool results as content blocks
    /// rather than the bare string our own decoder also accepts.
    private func toolResultPayload(_ text: String) -> JSONValue {
        .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])])])
    }

    private func usageObject(_ usage: Usage) -> JSONValue {
        .object([
            "input": .number(Double(usage.inputTokens)),
            "output": .number(Double(usage.outputTokens)),
            "cacheRead": .number(Double(usage.cacheHitTokens)),
            "cacheWrite": .number(0),
            "totalTokens": .number(Double(usage.totalTokens)),
        ])
    }

    private func stateData() -> [String: Any] {
        let snapshot = thread.snapshot()
        var model = modelObject(snapshot.model)
        if speed != nil { model["serviceTiers"] = ServiceTierSetting.tiers }
        var data: [String: Any] = [
            "model": model,
            "isStreaming": snapshot.isStreaming,
            "isCompacting": snapshot.isCompacting,
            "steeringMode": "all",
            "followUpMode": "one-at-a-time",
            "sessionId": sessionID,
            "autoCompactionEnabled": thread.autoCompactionEnabled,
            "messageCount": transcript.counts.total,
            "pendingMessageCount": snapshot.pendingMessageCount,
        ]
        if let thinking = snapshot.thinkingLevel {
            data["thinkingLevel"] = thinking
        }
        if let speed { data["serviceTier"] = speed.tier }
        if let file = sessionFile {
            data["sessionFile"] = file.path
        }
        data["checkpointRecovery"] = Recovery.failureState(thread: thread, transcript: transcript, recovery: recovery, sessionID: sessionID)
        return data
    }

    private func statsData() -> [String: Any] {
        let snapshot = thread.snapshot()
        let counts = transcript.counts
        let window = ModelCatalog.model(id: snapshot.model)?.contextWindow ?? contextWindow
        let percent = window > 0 ? Double(snapshot.contextTokens) / Double(window) * 100 : 0
        var data: [String: Any] = [
            "sessionId": sessionID,
            "userMessages": counts.user,
            "assistantMessages": counts.assistant,
            "toolCalls": snapshot.stats.toolCalls,
            "toolResults": counts.toolResults,
            "totalMessages": counts.total,
            "tokens": [
                "input": snapshot.usage.inputTokens,
                "output": snapshot.usage.outputTokens,
                "cacheRead": snapshot.usage.cacheHitTokens,
                "cacheWrite": 0,
                "total": snapshot.usage.totalTokens,
            ],
            "cost": Pricing.cost(for: snapshot.usage, model: snapshot.model) ?? 0,
            "contextUsage": [
                "tokens": snapshot.contextTokens,
                "contextWindow": window,
                "percent": percent,
            ],
        ]
        if let file = sessionFile { data["sessionFile"] = file.path }
        return data
    }

    private func respond(
        id: String?, command: String, success: Bool = true,
        data: [String: Any]? = nil, error: String? = nil
    ) {
        var record: [String: Any] = ["type": "response", "command": command, "success": success]
        if let id { record["id"] = id }
        if let data { record["data"] = data }
        if let error { record["error"] = error }
        out.object(record)
    }
}

// MARK: - Launch

struct Launch {
    var model = ProcessInfo.processInfo.environment["HARNESS_MODEL"] ?? "deepseek-flash"
    var baseURL = URL(string: "https://api.deepseek.com")!
    var providerID: String?
    var providerLabel: String?
    var apiKey = ""
    var useChatGPT = false
    var useAnthropicHelper = false
    var speed: String?
    var sessionDirectory: URL?
    var sessionID = UUID().uuidString.lowercased()
    var thinking: String?
    var maxTurns: Int?
    var compactAfter: Int?
    /// `--compact-at <percent>`: compact once the context holds this share of the window.
    var compactAtPercent: Int?
    /// `--context-window <tokens>`: the model's window, when the host knows it better than Kestrel's catalog.
    var contextWindow: Int?
    /// `--trim-context [clip,trigger,target,keep,gap]`: keep old tool output out of what the model is sent.
    var trimContext: ContextTrim.Limits?
    /// `--describe-images <provider>:<model>` (repeatable): who describes pictures for a model that can't view them.
    var describers: [(provider: String, model: String)] = []
    var hostToolTimeout: Double = 120
    var systemPrompt: String?
    /// A host's own instructions, after the built-in or replaced prompt.
    var appendedPrompt: String?
    var subagents = false
    /// A helper another agent runs (`ChildMode`).
    var child = false
    /// The built-in tools to offer, by name (`ChildMode.tools`); nil offers the usual set.
    var toolNames: [String]?
    /// Messages a new session starts with (`WireMessages`), one JSON message per line.
    var seedMessages: URL?
    var noBuiltins = false
    var noTools = false
    /// `--read-only`: reading and searching files only. No shell, edits, subagents, MCP servers or host tools.
    var readOnly = false
    var skillsDirectories: [URL] = []
    var promptDirectories: [URL] = []
    var mcpCommands: [String] = []
    var mcpTimeout: Double = 30
    var cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    /// Another harness's conversation to take into the session before serving it (`SeedHistory`).
    var seedHistory: URL?

    /// `apiKeys` are keys a host holds in memory, by provider ID. One is used only for that provider's own fixed
    /// endpoint, and never when this launch names its own base URL or key.
    static func parse(_ arguments: [String], apiKeys: [String: String] = [:]) -> Launch {
        var launch = Launch()
        var index = 0
        var modelSpecified = false
        var noSession = false
        var noSkills = false
        var endpointSpecified = false
        var base: String?
        var keySpecified = false
        func optionError(_ message: String) -> Never {
            FileHandle.standardError.write(Data("harness-rpc: \(message)\n".utf8))
            exit(2)
        }
        func next(_ flag: String) -> String? {
            let argument = arguments[index]
            if argument.hasPrefix(flag + "=") { return String(argument.dropFirst(flag.count + 1)) }
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("harness-rpc: \(flag) needs a value\n".utf8))
                return nil
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index].prefix(while: { $0 != "=" }) {
            case "--provider":
                guard launch.providerID == nil else { optionError("duplicate --provider") }
                guard let name = next("--provider") else { optionError("missing provider") }
                launch.providerID = name
                launch.useChatGPT = launch.providerID == "openai"
            case "--provider-label":
                guard let label = next("--provider-label"), !label.isEmpty else { optionError("missing provider label") }
                launch.providerLabel = label
            case "--no-session": noSession = true
            case "--no-tools": launch.noTools = true; launch.noBuiltins = true
            case "--no-builtin-tools": launch.noBuiltins = true
            case "--read-only": launch.readOnly = true
            case "--no-skills": noSkills = true
            case "--model":
                guard let model = next("--model"), !model.isEmpty else { optionError("missing model") }
                launch.model = model; modelSpecified = true
            case "--base-url":
                endpointSpecified = true
                base = next("--base-url") ?? ""
            case "--api-key":
                keySpecified = true
                launch.apiKey = next("--api-key") ?? launch.apiKey
            case "--session-dir":
                if let raw = next("--session-dir") { launch.sessionDirectory = URL(fileURLWithPath: raw) }
            case "--session-id": launch.sessionID = next("--session-id") ?? launch.sessionID
            case "--speed":
                guard let speed = next("--speed") else { optionError("missing --speed value") }
                launch.speed = speed
            case "--thinking": launch.thinking = next("--thinking")
            case "--approve":
                FileHandle.standardError.write(Data("harness-rpc: --approve has been removed; tools run with your account's access\n".utf8))
                exit(2)
            case "--max-turns":
                if let raw = next("--max-turns"), let value = Int(raw), value > 0 { launch.maxTurns = value }
            case "--host-tool-timeout":
                if let raw = next("--host-tool-timeout"), let value = Double(raw) { launch.hostToolTimeout = value }
            case "--compact-after":
                if let raw = next("--compact-after"), let value = Int(raw) { launch.compactAfter = value }
            case "--compact-at":
                if let raw = next("--compact-at"), let value = Int(raw), (10...95).contains(value) { launch.compactAtPercent = value }
            case "--context-window":
                if let raw = next("--context-window"), let value = Int(raw), value > 0 { launch.contextWindow = value }
            case "--trim-context":
                launch.trimContext = ContextTrim.Limits()
            case "--describe-images":
                if let raw = next("--describe-images"), let colon = raw.firstIndex(of: ":"), colon > raw.startIndex,
                   raw.index(after: colon) < raw.endIndex {
                    launch.describers.append((String(raw[..<colon]), String(raw[raw.index(after: colon)...])))
                }
            case "--trim-limits":
                if let raw = next("--trim-limits") { launch.trimContext = ContextTrim.Limits(raw) }
            case "--system-prompt-file":
                guard let file = next("--system-prompt-file"), let text = try? String(contentsOfFile: file, encoding: .utf8), !text.isEmpty else { optionError("cannot read system prompt file") }
                launch.systemPrompt = text
            case "--append-system-prompt-file":
                guard let file = next("--append-system-prompt-file"), let text = try? String(contentsOfFile: file, encoding: .utf8) else { optionError("cannot read appended system prompt file") }
                launch.appendedPrompt = text
            case "--subagents": launch.subagents = true
            case "--child": launch.child = true
            case "--tools":
                if let raw = next("--tools") {
                    launch.toolNames = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                }
            case "--seed-messages":
                if let raw = next("--seed-messages") { launch.seedMessages = URL(fileURLWithPath: raw) }
            case "--no-codemode":
                FileHandle.standardError.write(Data("harness-rpc: --no-codemode has been removed; Codemode is always available on macOS\n".utf8))
                exit(2)
            case "--skills":
                if let raw = next("--skills") { launch.skillsDirectories.append(URL(fileURLWithPath: raw)) }
            case "--prompts":
                if let raw = next("--prompts") { launch.promptDirectories.append(URL(fileURLWithPath: raw)) }
            case "--mcp":
                // One command line per flag, split on spaces.
                if let raw = next("--mcp") { launch.mcpCommands.append(raw) }
            case "--mcp-timeout":
                if let raw = next("--mcp-timeout"), let value = Double(raw), value > 0 { launch.mcpTimeout = value }
            case "--cwd":
                if let raw = next("--cwd") { launch.cwd = URL(fileURLWithPath: raw) }
            case "--seed-history":
                if let raw = next("--seed-history") { launch.seedHistory = URL(fileURLWithPath: raw) }
            default:
                break
            }
            index += 1
        }
        if noSession { launch.sessionDirectory = nil }
        if noSkills || launch.noTools { launch.skillsDirectories = [] }
        // Reading only: nothing that could act on anything, an MCP server's tools included.
        if launch.noBuiltins || launch.readOnly { launch.subagents = false; launch.mcpCommands = [] }
        if let speed = launch.speed, !ServiceTierSetting.tiers.contains(speed) {
            optionError("--speed takes standard or fast")
        }
        if launch.useChatGPT {
            #if os(macOS)
            guard !endpointSpecified, !keySpecified else { optionError("--provider openai cannot be combined with --base-url or --api-key") }
            guard modelSpecified, !launch.model.isEmpty else { optionError("pass --model with a model from `kestrel models openai`") }
            return launch
            #else
            optionError("ChatGPT sign-in is available on macOS")
            #endif
        }
        do {
            let route = try ProviderRoute(name: launch.providerID, base: base, key: keySpecified ? launch.apiKey : nil,
                                          environment: ProcessInfo.processInfo.environment)
            if launch.providerID != nil, route.id != "deepseek", !modelSpecified || launch.model.isEmpty { optionError("pass --model for this provider") }
            launch.providerID = route.id
            launch.baseURL = route.endpoint
            // Only OpenAI's own API takes a speed; another endpoint might reject or misread the field.
            if launch.speed != nil, route.id != "openai-api" || base != nil {
                optionError("--speed requires --provider openai or openai-api")
            }
            launch.apiKey = (!keySpecified && base == nil ? route.trustedKey(from: apiKeys) : nil) ?? route.key
            if route.id == "anthropic", launch.apiKey.isEmpty, !keySpecified {
                #if os(macOS)
                launch.useAnthropicHelper = true
                #else
                optionError("set ANTHROPIC_API_KEY to use Anthropic models")
                #endif
            }
        } catch { optionError(String(describing: error)) }
        return launch
    }
}

/// Kestrel's RPC server as a library, so an app can serve a thread from its own executable.
public enum KestrelServer {
    /// Whether `arguments` (without the program name) are Codemode's request to run its worker in this executable.
    public static func isWorkerLaunch(_ arguments: [String]) -> Bool {
        #if os(macOS)
        return arguments.elementsEqual([CodemodeWorker.argument])
        #else
        return false
        #endif
    }

    #if os(macOS)
    /// Prints the models of every provider that is set up on this Mac, as one JSON object, and exits: for a host's model
    /// picker. A provider whose list can't be read is left out; nothing here signs in or prompts.
    static func listModels(apiKeys: [String: String] = [:]) async -> Never {
        let levels = ["low", "medium", "high", "max"]
        var models: [[String: Any]] = []
        if let helper = AnthropicCredentialHelper.installed(), await helper.ready(), let listed = try? await helper.models() {
            models += listed.map { ["provider": "anthropic", "id": $0.id, "name": $0.displayName ?? $0.id, "reasoning": true,
                                    "thinkingLevels": levels, "images": true] }
        }
        let chatGPT = ChatGPTAccount()
        if (try? await chatGPT.localPlanAuthorized()) == true, let listed = try? await chatGPT.models() {
            models += listed.map { ["provider": "openai", "id": $0.slug, "name": $0.displayName, "reasoning": true, "serviceTiers": ServiceTierSetting.tiers,
                                    "thinkingLevels": levels, "images": true] }
        }
        let environment = ProcessInfo.processInfo.environment
        if let route = try? ProviderRoute(name: "deepseek", base: nil, key: nil, environment: environment), !route.key.isEmpty {
            models += ModelCatalog.known.map(deepSeekEntry)
        }
        var configured = apiKeys
        if configured["opencode-go"] == nil { configured["opencode-go"] = environment["OPENCODE_API_KEY"] }
        models += await keyedModels(apiKeys: configured)
        models += await geminiModels(environment: environment)
        models = uniqueModels(models)
        let data = (try? JSONSerialization.data(withJSONObject: ["version": 1, "models": models], options: .sortedKeys)) ?? Data("{}".utf8)
        FileHandle.standardOutput.write(data + Data([10]))
        exit(0)
    }

    private static func deepSeekEntry(_ info: ModelInfo) -> [String: Any] {
        ["provider": "deepseek", "id": info.id, "name": info.name, "reasoning": info.supportsThinking,
         "thinkingLevels": info.thinkingLevels, "images": info.supportsImages, "contextWindow": info.contextWindow]
    }

    /// Live catalogs of the providers a host holds a key for. One that can't be read is left out, with no detail
    /// kept: an error could echo the request. Providers are asked together and listed in a fixed order.
    static func keyedModels(apiKeys: [String: String], session: URLSession = ChatGPTHTTP.session) async -> [[String: Any]] {
        let order = ["anthropic", "openai-api", "kimi", "deepseek", "opencode-go"]
        let lists = await withTaskGroup(of: (Int, [String]).self) { group in
            for (index, id) in order.enumerated() {
                guard let key = apiKeys[id], ProviderRoute.isUsableKey(key) else { continue }
                group.addTask {
                    guard let route = try? ProviderRoute(name: id, base: nil, key: key, environment: [:]),
                          route.trustedKey(from: [id: key]) != nil,
                          let ids = try? await route.availableIDs(session: session) else { return (index, []) }
                    return (index, ids)
                }
            }
            var results: [(Int, [String])] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }
        }
        return lists.flatMap { entry in entry.1.map { modelEntry(provider: order[entry.0], id: $0) } }
    }

    private static func modelEntry(provider: String, id: String) -> [String: Any] {
        if provider == "deepseek", let info = ModelCatalog.model(id: id) { return deepSeekEntry(info) }
        var entry: [String: Any] = ["provider": provider, "id": id, "name": id, "reasoning": false, "thinkingLevels": [String](), "images": false]
        if provider == "openai-api", isChatModel(id) { entry["serviceTiers"] = ServiceTierSetting.tiers }
        return entry
    }

    /// OpenAI lists images, audio and embeddings beside chat models; only a chat model takes a speed.
    static func isChatModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        return !["image", "realtime", "audio", "tts", "transcribe", "whisper", "embedding", "moderation", "dall-e"].contains { lower.contains($0) }
    }

    /// Gemini models, when a Cloud project is set and Kestrel's own Google account is signed in.
    static func geminiModels(environment: [String: String], cli: GoogleCloudCLI = .standard,
                             session: URLSession = ChatGPTHTTP.session, catalog: URL = GeminiCatalog.publisherModels,
                             token: (@Sendable () async throws -> String)? = nil) async -> [[String: Any]] {
        guard (try? ProviderRoute(name: "gemini", base: nil, key: nil, environment: environment)) != nil,
              let project = environment["GOOGLE_CLOUD_PROJECT"],
              (try? await cli.activeAccount()) != nil,
              let bearer = try? await (token ?? { try await GoogleAccount.shared.accessToken() })(),
              let ids = try? await GeminiCatalog.ids(token: bearer, project: project, session: session, catalog: catalog) else { return [] }
        return ids.map { modelEntry(provider: "gemini", id: $0) }
    }

    /// The first of two models with the same provider and ID wins, so a sign-in or helper outranks a typed key.
    static func uniqueModels(_ models: [[String: Any]]) -> [[String: Any]] {
        var seen = Set<String>()
        return models.filter { seen.insert("\($0["provider"] ?? "")\u{0}\($0["id"] ?? "")").inserted }
    }
    #endif

    /// Serves one thread on stdin and stdout until stdin closes, then exits. `arguments` are harness-rpc's flags.
    /// `--copy-session <file> --to <dir> [--id <id>] [--cwd <folder>] [--move]`: a host's way to take a conversation
    /// with its folder (`--move` removes the original once the copy is whole) or to branch all of one under a new id,
    /// without a server running. The transcript goes with it. Prints the new session file and exits 0, or the reason and 1.
    static func copySession(_ arguments: [String]) -> Never {
        var values: [String: String] = [:]
        var move = false
        var index = 1
        while index < arguments.count {
            if arguments[index] == "--move" { move = true; index += 1; continue }
            if index + 1 < arguments.count { values[arguments[index]] = arguments[index + 1] }
            index += 2
        }
        guard let first = arguments.first, let to = values["--to"] else {
            FileHandle.standardError.write(Data("usage: --copy-session <file> --to <dir> [--id <id>] [--cwd <folder>] [--move]\n".utf8))
            exit(2)
        }
        let source = URL(fileURLWithPath: first)
        do {
            let target = try SessionStore.copy(from: source, to: URL(fileURLWithPath: to, isDirectory: true), id: values["--id"],
                                               workingDirectory: values["--cwd"].map { URL(fileURLWithPath: $0, isDirectory: true) })
            let files = FileManager.default
            let transcript = source.deletingPathExtension().appendingPathExtension(Transcript.fileExtension)
            if files.fileExists(atPath: transcript.path) {
                try? files.copyItem(at: transcript, to: target.deletingPathExtension().appendingPathExtension(Transcript.fileExtension))
            }
            if move, target.standardizedFileURL != source.standardizedFileURL {
                try? files.removeItem(at: source)
                try? files.removeItem(at: transcript)
            }
            print(target.path)
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// A provider for describing pictures (`--describe-images`), set up as a launch for `id` would be: the ChatGPT
    /// account, Anthropic's helper or key, or a keyed endpoint. Nil when it isn't set up here.
    static func describerProvider(_ id: String, apiKeys: [String: String]) -> (any ChatProvider)? {
        #if os(macOS)
        if id == "openai" { return OpenAIResponsesProvider(account: ChatGPTAccount(), speed: ServiceTierSetting(fast: false)) }
        #endif
        let environment = ProcessInfo.processInfo.environment
        guard let route = try? ProviderRoute(name: id, base: nil, key: nil, environment: environment) else { return nil }
        let key = route.trustedKey(from: apiKeys) ?? route.key
        #if os(macOS)
        if route.id == "anthropic", key.isEmpty { return AnthropicProvider() }
        #endif
        guard !key.isEmpty || route.id == "gemini" else { return nil }
        return OpenAIProvider(baseURL: route.endpoint, apiKey: key, providerID: route.id)
    }

    /// A host may serve `@host:<model>` image descriptions using its own credentials and transport.
    /// Inputs are the selected model, system instruction, contextual prompt, base64 data and MIME type.
    /// Return nil on failure and honor task cancellation. No session or tools are passed to the host.
    public typealias HostImageDescriber = @Sendable (String, String, String, String, String) async -> String?

    private struct HostReader: ChatProvider {
        let describe: HostImageDescriber

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
            AsyncThrowingStream { continuation in
                let task = Task {
                    defer { continuation.finish() }
                    guard case .userImages(let prompt, let images) = request.messages.first, let image = images.first,
                          let words = await describe(request.model, request.systemPrompt ?? "", prompt, image.data, image.mimeType)
                    else { return }
                    continuation.yield(.done(turn: AssistantTurn(text: words), usage: nil))
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    static func imageProvider(_ id: String, primaryID: String, primary: any ChatProvider,
                              host: HostImageDescriber?, resolve: (String) -> (any ChatProvider)?) -> (any ChatProvider)? {
        if id == "@host" { return host.map { HostReader(describe: $0) } }
        // A display label may name another provider (e.g. openai-api labelled openai).
        return id == primaryID ? primary : resolve(id)
    }

    /// `apiKeys` maps a provider ID to a key the host read itself, for example from the Keychain. They stay in this
    /// process: never in the environment or arguments. A key is used only for `anthropic`, `openai-api`, `kimi`, `opencode-go` or
    /// `deepseek` at their own fixed endpoints, and a launch's own `--api-key` or `--base-url` keeps priority.
    public static func main(arguments: [String], apiKeys: [String: String] = [:],
                            hostImageDescriber: HostImageDescriber? = nil) async -> Never {
        #if os(macOS)
        if isWorkerLaunch(arguments) { CodemodeWorker.run() }
        if arguments == ["--list-models"] { await listModels(apiKeys: apiKeys) }
        #endif
        if arguments.first == "--copy-session" { copySession(Array(arguments.dropFirst())) }
        let launch = Launch.parse(arguments, apiKeys: apiKeys)
        if !launch.useChatGPT && !launch.useAnthropicHelper && launch.providerID != "gemini" && launch.apiKey.isEmpty {
            // Metadata commands work before sign-in; a prompt fails as authentication.
            FileHandle.standardError.write(Data("harness-rpc: no API key in the environment; prompts will fail\n".utf8))
        }

        let session: SessionStore?
        do {
            // The seed goes into the session before it is opened to serve, so the thread starts with all of it.
            if let seed = launch.seedHistory {
                guard let directory = launch.sessionDirectory else { throw SeedHistory.Failure(description: "--seed-history needs a session") }
                let url = try SessionStore.path(in: directory, id: launch.sessionID)
                let store = try SessionStore(url: url, id: launch.sessionID, workingDirectory: launch.cwd)
                let seeded = Transcript(session: store, provider: launch.providerLabel ?? launch.providerID ?? "deepseek", model: launch.model)
                try SeedHistory.apply(seed, session: store, transcript: seeded)
            }
            session = try launch.sessionDirectory.map { directory in
                let url = try SessionStore.path(in: directory, id: launch.sessionID)
                // A new session that starts from a copy of another conversation: write it, then open the session as saved.
                if let seed = launch.seedMessages, (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0 == 0 {
                    let messages = WireMessages.read((try? Data(contentsOf: seed)) ?? Data())
                    try SessionStore(url: url, id: launch.sessionID, workingDirectory: launch.cwd).append(messages)
                }
                return try SessionStore(url: url, id: launch.sessionID, workingDirectory: launch.cwd)
            }
        } catch {
            FileHandle.standardError.write(Data("harness-rpc: could not open the session: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
        let sessionFile = session?.url

        // ChatGPT, and OpenAI's own API at its own endpoint, take a speed; nothing else does.
        let speed = launch.useChatGPT || (launch.providerID == "openai-api"
            && ProviderRoute.trustedEndpoints["openai-api"] == launch.baseURL.absoluteString)
            ? ServiceTierSetting(fast: launch.speed == "fast") : nil
        let provider: any ChatProvider
        #if os(macOS)
        if launch.useChatGPT, let speed {
            provider = OpenAIResponsesProvider(account: ChatGPTAccount(), speed: speed, conversation: launch.sessionID)
        } else if launch.useAnthropicHelper {
            provider = AnthropicProvider()
        } else {
            var compatible = OpenAIProvider(baseURL: launch.baseURL, apiKey: launch.apiKey, providerID: launch.providerID)
            compatible.speed = speed
            compatible.promptCacheKey = launch.sessionID
            provider = compatible
        }
        #else
        provider = OpenAIProvider(baseURL: launch.baseURL, apiKey: launch.apiKey)
        #endif
        let workspace = Workspace(root: launch.cwd)
        let stop = StopFlag()
        let skills = SkillCatalog.discover(in: launch.skillsDirectories)
        let toolOutputs = ToolOutputStore.standard
        var tools: [any Tool] = launch.noBuiltins ? []
            : launch.readOnly ? DefaultTools.readOnly(workspace: workspace, outputStore: toolOutputs, shouldStop: { stop.isStopped })
            : launch.toolNames.map { ChildMode.tools(named: $0, workspace: workspace, outputStore: toolOutputs, shouldStop: { stop.isStopped }) }
            ?? DefaultTools.coding(workspace: workspace, outputStore: toolOutputs, shouldStop: { stop.isStopped })
        // A helper's own tools: its parent's channel, and a wait that hears the parent while it waits on a job.
        let pendingInput = PendingInput()
        if launch.child {
            if launch.toolNames?.contains(ChildMode.parentMessage) ?? true { tools.append(ParentMessageTool()) }
            if tools.contains(where: { $0.name == "shell" }), launch.toolNames?.contains(ChildMode.waitTool) ?? true {
                tools.append(WaitTool(cwd: launch.cwd, pending: { pendingInput.value }))
            }
        }
        if !skills.isEmpty {
            tools.append(SkillTool(skills: skills))
        }
        if launch.subagents {
            // Built from the tools above, so the child cannot spawn another child.
            tools.append(SubagentTool(provider: provider, model: launch.model,
                                      systemPrompt: DefaultTools.codingSystemPrompt, tools: tools))
        }
        var mcpClients: [MCPClient] = []
        var mcpRemotes: [MCPHTTPClient] = []
        let out = Output()
        #if os(macOS) || os(Linux)
        // Servers the host signs in to connect once it can answer (`HostSignIns`), after the server starts reading.
        let signIns = HostSignIns(timeout: launch.hostToolTimeout) { record in out.object(record) }
        // Placeholders in a server's env and headers read the environment Kestrel started with.
        let environment = ProcessInfo.processInfo.environment
        for command in launch.mcpCommands {
            // Three ways to name a server. Words split on spaces; a JSON array is the command's words as they are, for
            // a path with spaces; a JSON object is a named server (`MCPServerSpec`), whose tools are called
            // `mcp__<name>__<tool>` so two servers can offer the same one.
            let label = MCPServerSpec.label(command)
            let spec: MCPServerSpec
            do {
                spec = try MCPServerSpec.parse(command, cwd: launch.cwd, environment: environment)
            } catch {
                // Names a missing variable, never a value or the command, which may hold a token.
                FileHandle.standardError.write(Data("harness-rpc: mcp \(label) not started: \(error.description)\n".utf8))
                continue
            }
            let prefix = spec.name.map { "mcp__\($0)__" }
            let timeout = spec.timeout ?? launch.mcpTimeout
            if spec.hostSignIn, case .http(let url, let headers) = spec.transport {
                _ = signIns.add(spec, label: label, url: url, headers: headers, timeout: timeout)
                continue
            }
            do {
                let caller: any MCPToolCalling
                let info: MCPServerInfo
                let remoteTools: [MCPTool]
                switch spec.transport {
                case .http(let url, let headers):
                    let client = MCPHTTPClient(url: url, headers: headers, timeout: timeout)
                    info = try await client.initialize()
                    remoteTools = try await client.listTools()
                    mcpRemotes.append(client)
                    caller = client
                case .stdio(let parts, let serverEnvironment, let cwd):
                    let client = try MCPClient(command: parts, cwd: cwd ?? launch.cwd, timeout: timeout, environment: serverEnvironment)
                    info = try await client.initialize()
                    remoteTools = try await client.listTools()
                    mcpClients.append(client)
                    caller = client
                }
                var skipped: [String] = []
                for remote in remoteTools where spec.offers(remote.name) {
                    let name = (prefix ?? "") + remote.name
                    // A server exposing the same name as a local tool would never be
                    // reached; say so instead of shipping a dead tool.
                    if tools.contains(where: { $0.name == name }) {
                        skipped.append(name)
                        continue
                    }
                    tools.append(MCPToolAdapter(client: caller, tool: remote, name: name, refusal: spec.refusal(remote, as: name)))
                }
                let offered = remoteTools.filter { spec.offers($0.name) }.count
                var report = "harness-rpc: mcp \(info.name) \(info.version): \(offered - skipped.count) tool(s)"
                if !skipped.isEmpty { report += ", skipped duplicates: \(skipped.joined(separator: ", "))" }
                FileHandle.standardError.write(Data((report + "\n").utf8))
            } catch {
                // Never the command itself: a server's headers may hold a token.
                FileHandle.standardError.write(Data("harness-rpc: mcp \(label) failed to initialize\n".utf8))
            }
        }
        #endif
        defer {
            for client in mcpClients { client.close() }
            for client in mcpRemotes { client.close() }
        }
        let contextWindow = launch.contextWindow ?? ModelCatalog.model(id: launch.model)?.contextWindow ?? 1_000_000
        let compactAfter = launch.compactAfter ?? launch.compactAtPercent.map { contextWindow * $0 / 100 } ?? (contextWindow * 3 / 4)
        let builtinPrompt = launch.noBuiltins ? "" : launch.readOnly ? DefaultTools.readOnlySystemPrompt : DefaultTools.codingSystemPrompt
        let basePrompt = [launch.systemPrompt ?? builtinPrompt, launch.appendedPrompt ?? "", SkillCatalog.promptSection(skills)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let thread = AgentThread(
            sessionID: launch.sessionID,
            session: session,
            model: launch.model,
            thinkingLevel: launch.thinking,
            provider: provider,
            tools: tools,
            systemPrompt: basePrompt,
            maxTurns: launch.maxTurns ?? 25,
            compaction: CompactionPolicy(thresholdTokens: compactAfter, keepRecentMessages: 4),
            outputStore: toolOutputs,
            stopFlag: stop
        )

        thread.setContext(window: contextWindow, compaction: nil)
        let describers: @Sendable ([(provider: String, model: String)]) -> ImageDescriber? = { [launch, provider] wanted in
            let candidates = wanted.compactMap { entry -> ImageDescriber.Candidate? in
                let serving = imageProvider(entry.provider, primaryID: launch.providerID ?? "deepseek", primary: provider,
                                            host: hostImageDescriber) { describerProvider($0, apiKeys: apiKeys) }
                return serving.map { ImageDescriber.Candidate(provider: $0, model: entry.model, label: "\(entry.provider)/\(entry.model)") }
            }
            return candidates.isEmpty ? nil : ImageDescriber(candidates: candidates, file: ImageDescriber.file(beside: session?.url))
        }
        thread.setImageDescriber(describers(launch.describers))
        if let limits = launch.trimContext {
            thread.setContextTrim(ContextTrim(limits: limits, file: ContextTrim.file(beside: session?.url)))
        }
        pendingInput.thread = thread
        let pause = launch.child ? ChildMode.Pause() : nil
        let launchGate = tools.contains(where: { $0.name == ChildMode.waitTool }) ? ChildMode.sleepGate : nil
        thread.setToolGate(launchGate)
        #if os(macOS) || os(Linux)
        if !signIns.isEmpty {
            // A run's passes wait for them as pi's prompts wait for its servers, and pick up a sign-in made since.
            thread.setBeforeRun { [weak thread] in
                guard let thread else { return }
                await signIns.beforeRun(thread: thread)
            }
            signIns.start(thread: thread) { message in
                out.object(["type": "extension_ui_request", "id": UUID().uuidString.lowercased(), "method": "notify",
                            "message": message, "notifyType": "warning"])
            }
        }
        defer { signIns.closeAll() }
        #endif
        let bridge = HostToolBridge(timeout: launch.hostToolTimeout) { record in out.object(record) }
        let hold = BoundaryHold { out.object(["type": "boundary_held", "sessionId": launch.sessionID]) }
        // Before each model request a paused helper waits for its parent, then a host's hold may keep the run at that boundary.
        thread.setBeforeRequest { [pause] conversation in
            await pause?.wait()
            guard !stop.isStopped else { return }
            await hold.wait(conversation)
        }
        let gate = HostGate(timeout: launch.hostToolTimeout) { record in out.object(record) }
        let hooks = HostHooks(timeout: launch.hostToolTimeout) { record in out.object(record) }
        var server = Server(
            thread: thread,
            transcript: Transcript(session: session, provider: launch.providerLabel ?? launch.providerID ?? "deepseek", model: launch.model),
            out: out,
            bridge: bridge,
            gate: gate,
            hooks: hooks,
            describers: describers,
            basePrompt: basePrompt,
            providerID: launch.providerID ?? "deepseek",
            providerLabel: launch.providerLabel ?? launch.providerID ?? "deepseek",
            useAnthropicHelper: launch.useAnthropicHelper,
            allowHostTools: !launch.noTools && !launch.readOnly,
            commands: Commands(skills: skills, templates: Commands.templates(in: launch.promptDirectories)),
            sessionID: launch.sessionID,
            sessionFile: sessionFile,
            recovery: Recovery(session: sessionFile),
            contextWindow: contextWindow,
            maxOutput: ModelCatalog.model(id: launch.model)?.maxOutputTokens ?? 384_000,
            speed: speed,
            hold: hold,
            pause: pause,
            childTools: launch.child ? ChildMode.available(launch.toolNames ?? tools.map(\.name), tools: tools) : nil,
            launchGate: launchGate
        )
        #if os(macOS) || os(Linux)
        server.signIns = signIns
        #endif
        server.run()
        exit(0)
    }
}

/// Whether a message from the host waits for the thread: what a helper's `wait` listens for.
final class PendingInput: @unchecked Sendable {
    private let lock = NSLock()
    private weak var owner: AgentThread?
    var thread: AgentThread? {
        get { lock.withLock { owner } }
        set { lock.withLock { owner = newValue } }
    }
    var value: Bool { thread?.hasPendingInput ?? false }
}

/// The host's instructions by section (`set_instructions`). They join in the order of their names, the unnamed one
/// first, so the same sections always make the same prompt, byte for byte (prompt caching).
final class InstructionSections: @unchecked Sendable {
    private let lock = NSLock()
    private var sections: [String: String] = [:]

    /// Sets `section` to `text` (empty removes it) and returns every section, joined.
    func set(_ section: String, _ text: String) -> String {
        lock.withLock {
            sections[section] = text.isEmpty ? nil : text
            return sections.keys.sorted().compactMap { sections[$0] }.joined(separator: "\n\n")
        }
    }
}
