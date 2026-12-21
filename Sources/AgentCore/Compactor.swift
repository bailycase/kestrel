import Foundation

public struct CompactionPolicy: Sendable, Equatable {
    /// Compact once the last request's prompt tokens pass this.
    public var thresholdTokens: Int
    /// Messages kept verbatim at the end of the conversation.
    public var keepRecentMessages: Int
    /// Ceiling on the estimated tokens kept verbatim, so one huge tool result
    /// cannot survive the cut and refill the context.
    public var keepRecentTokens: Int

    public init(thresholdTokens: Int, keepRecentMessages: Int = 8, keepRecentTokens: Int = 20_000) {
        self.thresholdTokens = thresholdTokens
        self.keepRecentMessages = keepRecentMessages
        self.keepRecentTokens = keepRecentTokens
    }

    public static func standard(contextWindow: Int) -> CompactionPolicy {
        CompactionPolicy(thresholdTokens: Int(Double(contextWindow) * 0.75))
    }
}

/// Replaces the older part of a conversation with a written summary, using the
/// same model in one tool-free request. The recent messages stay verbatim so
/// the agent keeps its working state.
public enum Compactor {
    /// How a compacted context's first message, the summary, begins.
    public static let summaryPrefix = "[Summary of the earlier conversation]\n"

    static let maxTranscriptCharacters = 240_000
    package static let maxAutomaticAttempts = 3

    public static func needsCompaction(_ stats: RunStats, policy: CompactionPolicy) -> Bool {
        stats.contextTokens > policy.thresholdTokens
    }

    public struct CompactionResult: Sendable, Equatable {
        public var messages: [Message]
        public var summary: String
    }

    public static func compact(
        _ messages: [Message],
        provider: any ChatProvider,
        config: AgentConfig,
        policy: CompactionPolicy
    ) async throws -> [Message] {
        try await summarize(messages, provider: provider, config: config, policy: policy).messages
    }

    /// Compacts and returns the summary it wrote, so a caller can report what
    /// changed. `instructions` becomes part of what the summarizer is asked for.
    public static func summarize(
        _ messages: [Message],
        provider: any ChatProvider,
        config: AgentConfig,
        policy: CompactionPolicy,
        instructions: String? = nil
    ) async throws -> CompactionResult {
        let unchanged = CompactionResult(messages: messages, summary: "")
        guard messages.count > 2 else { return unchanged }
        // The kept tail must start at a user message. Cutting between an
        // assistant's tool call and its result leaves a transcript the provider
        // rejects, so walk back to the last turn start before the window. When
        // there is none (a long run of tool turns), walk forward to the next
        // turn start instead.
        var tailCount = 0
        var tailTokens = 0
        for message in messages.reversed().prefix(max(0, policy.keepRecentMessages)) {
            let size = estimatedTokens([message])
            if tailTokens + size > policy.keepRecentTokens, tailCount > 0 { break }
            tailTokens += size
            tailCount += 1
        }
        var boundary = messages.count - max(tailCount, 1)
        while boundary > 0, !isTurnStart(messages[boundary]) {
            boundary -= 1
        }
        if boundary == 0 {
            boundary = messages.count - max(tailCount, 1)
            while boundary < messages.count, !isTurnStart(messages[boundary]) {
                boundary += 1
            }
        }
        if boundary == 0 || boundary >= messages.count {
            // One long turn has no user message to cut at. An assistant message
            // that asks for tools is a safe start: the summary before it is a
            // user message, and the call keeps its results.
            boundary = messages.count - max(tailCount, 1)
            while boundary < messages.count {
                if case .assistant(let turn) = messages[boundary], !turn.toolCalls.isEmpty { break }
                boundary += 1
            }
        }
        guard boundary > 0, boundary < messages.count else { return unchanged }
        let older = messages[..<boundary]
        let recent = Array(messages[boundary..<messages.count])

        let summaryPrefix = Self.summaryPrefix
        // Keep the prior checkpoint verbatim, outside the bounded transcript,
        // but do not copy it into both the system prompt and the transcript.
        let carried: String?
        if case .user(let first) = older.first, first != summaryPrefix, first.hasPrefix(summaryPrefix) {
            carried = first
        } else {
            carried = nil
        }
        let transcript = render(carried == nil ? older : older.dropFirst())

        var systemPrompt = """
        You summarize a coding session so another agent can continue the work.
        Keep file paths, commands, decisions, what is finished and what is left.
        Write plain prose, no preamble, under 400 words.
        """
        if carried != nil {
            systemPrompt += "\n\nCarry forward the relevant facts from the earlier summary in the user message."
        }
        if let instructions, !instructions.isEmpty {
            systemPrompt += "\n\nThe caller asked for this in particular:\n" + instructions
        }

        let conversation = "Conversation so far:\n\n" + transcript
        var request = ChatRequest(
            model: config.model,
            systemPrompt: systemPrompt,
            messages: [.user(carried.map { $0 + "\n\n" + conversation } ?? conversation)],
            thinkingLevel: config.thinkingLevel
        )

        request.purpose = .compaction
        var completed: AssistantTurn?
        var summaryUsage: Usage?
        defer { config.recordCompactionUsage?(summaryUsage) }
        do {
            for try await event in provider.stream(request) {
                try Task.checkCancellation()
                if case .done(let turn, let usage) = event {
                    summaryUsage = usage
                    completed = turn
                    break
                }
            }
        } catch {
            throw RunFailure(error) ?? .transport("summary request failed")
        }
        guard let completed else {
            throw RunFailure.transport("summary stream ended without a completed response")
        }
        if let failure = RunFailure(finishReason: completed.finishReason) { throw failure }
        guard completed.finishReason != .toolCalls, completed.toolCalls.isEmpty else {
            throw RunFailure.transport("summary request returned tool calls instead of a summary")
        }
        let trimmed = completed.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return unchanged }

        var compacted: [Message] = [
            .user(summaryPrefix + trimmed)
        ]
        compacted.append(contentsOf: trimTail(recent, tokenBudget: policy.keepRecentTokens))
        return CompactionResult(messages: compacted, summary: trimmed)
    }

    /// The kept tail can still be dominated by one huge tool result. Truncating
    /// those keeps the call and its result paired while dropping the bulk.
    static func trimTail(_ messages: [Message], tokenBudget: Int) -> [Message] {
        guard tokenBudget > 0, estimatedTokens(messages) > tokenBudget else { return messages }
        let charactersPerMessage = max((tokenBudget / max(messages.count, 1)) * 4, 400)
        return messages.map { message in
            guard case .tool(let result) = message else { return message }
            let count = countCharacters(in: result.content)
            guard count > charactersPerMessage else { return message }
            var trimmed = result
            trimmed.content = String(result.content.prefix(charactersPerMessage))
                + "\n[result truncated while compacting: \(count) characters]"
            return .tool(trimmed)
        }
    }

    /// Automatic checkpoints should free space, not just reduce the message count.
    package static func reducedTokenEstimate(_ compacted: [Message], comparedTo original: [Message]) -> Int? {
        guard compacted.count < original.count else { return nil }
        let estimate = estimatedTokens(compacted)
        return estimate < estimatedTokens(original) ? estimate : nil
    }

    /// A cheap size estimate, used after compaction when no request has reported
    /// real usage yet: about four characters per token.
    public static func estimatedTokens(_ messages: [Message]) -> Int {
        let characters = messages.reduce(0) { total, message in total + characterCount(message) }
        return max(characters / 4, 1)
    }

    private static func characterCount(_ message: Message) -> Int {
        switch message {
        case .user(let text):
            return countCharacters(in: text)
        case .userImages(let text, let images):
            return countCharacters(in: text) + images.count * 512
        case .assistant(let turn):
            return countCharacters(in: turn.text) + turn.toolCalls.reduce(0) {
                $0 + $1.name.count + countCharacters(in: $1.arguments)
            }
        case .tool(let result):
            return countCharacters(in: result.content)
        }
    }

    private static func countCharacters(in text: String) -> Int {
        guard text.utf8.count >= 16 * 1024 else { return text.count }
        // Each ASCII byte is one Character, except that CRLF counts as one.
        let count = text.utf8.withContiguousStorageIfAvailable { bytes -> Int? in
            let raw = UnsafeRawBufferPointer(bytes)
            let cr = SIMD16<UInt8>(repeating: 13)
            let one = SIMD16<UInt8>(repeating: 1)
            var i = 0
            while i <= raw.count - 64 {
                let a = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                let b = raw.loadUnaligned(fromByteOffset: i + 16, as: SIMD16<UInt8>.self)
                let c = raw.loadUnaligned(fromByteOffset: i + 32, as: SIMD16<UInt8>.self)
                let d = raw.loadUnaligned(fromByteOffset: i + 48, as: SIMD16<UInt8>.self)
                if (a | b | c | d).max() >= 128 { return nil }
                let hasCR = (a .== cr) .| (b .== cr) .| (c .== cr) .| (d .== cr)
                if SIMD16<UInt8>.zero.replacing(with: one, where: hasCR).max() != 0 {
                    return asciiCountWithCRLF(raw, from: i)
                }
                i += 64
            }
            if raw[i...].allSatisfy({ $0 < 128 && $0 != 13 }) { return raw.count }
            return asciiCountWithCRLF(raw, from: i)
        }
        return (count ?? nil) ?? text.count
    }

    // Count pairs only from the first block with CR. Earlier blocks had no CR,
    // so a pair cannot start there. Leave a lookahead byte at SIMD boundaries.
    @inline(never)
    private static func asciiCountWithCRLF(_ raw: UnsafeRawBufferPointer, from start: Int) -> Int? {
        let cr = SIMD16<UInt8>(repeating: 13)
        let lf = SIMD16<UInt8>(repeating: 10)
        let one = SIMD16<UInt8>(repeating: 1)
        var pairs = 0
        var i = start
        while i < raw.count - 16 {
            let bytes = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
            if bytes.max() >= 128 { return nil }
            let next = raw.loadUnaligned(fromByteOffset: i + 1, as: SIMD16<UInt8>.self)
            let mask = (bytes .== cr) .& (next .== lf)
            pairs += Int(SIMD16<UInt8>.zero.replacing(with: one, where: mask).wrappedSum())
            i += 16
        }
        while i < raw.count {
            if raw[i] >= 128 { return nil }
            if raw[i] == 13, i + 1 < raw.count, raw[i + 1] == 10 { pairs += 1 }
            i += 1
        }
        return raw.count - pairs
    }

    static func render(_ messages: some RandomAccessCollection<Message>) -> String {
        var transcript = ""
        var remaining = maxTranscriptCharacters
        for (index, message) in messages.enumerated() {
            var line: String
            switch message {
            case .user(let text):
                line = "USER: \(text)"
            case .userImages(let text, let images):
                line = "USER: \(text) [\(images.count) image(s)]"
            case .assistant(let turn):
                line = "ASSISTANT: \(turn.text)"
                for call in turn.toolCalls {
                    if call.arguments.utf8.count > remaining,
                       let first = call.arguments.utf8.first, first < 128 {
                        // The label ends in a space, separate from the first ASCII character.
                        // If the cut is inside the argument, no later call can affect that boundary.
                        let label = line + "\n  tool \(call.name) "
                        let budget = remaining - label.count
                        if budget >= 0 {
                            let prefix = call.arguments.prefix(budget)
                            if prefix.endIndex != call.arguments.endIndex {
                                transcript += label
                                transcript.append(contentsOf: prefix)
                                return transcript + "\n[transcript truncated]"
                            }
                        }
                    }
                    line += "\n  tool \(call.name) \(call.arguments)"
                }
            case .tool(let result):
                let status = result.isError ? "error" : "ok"
                line = "TOOL \(result.name) (\(status)): \(result.content)"
            }
            // Include the separator before counting so a trailing CR and its LF stay together.
            if index + 1 < messages.count { line += "\n\n" }
            if line.utf8.count > remaining {
                let prefix = line.prefix(remaining)
                if prefix.endIndex != line.endIndex {
                    transcript.append(contentsOf: prefix)
                    return transcript + "\n[transcript truncated]"
                }
            }
            transcript += line
            remaining -= countCharacters(in: line)
        }
        return transcript
    }
}

extension Compactor {
    static func isTurnStart(_ message: Message) -> Bool {
        switch message {
        case .user, .userImages:
            return true
        case .assistant, .tool:
            return false
        }
    }
}
