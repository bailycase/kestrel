import Foundation

/// A stop request the thread and its tools share, so aborting reaches a command
/// that is already running instead of waiting for it.
public final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    public var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

public struct ThreadSnapshot: Sendable {
    public var sessionID: String
    public var sessionFile: URL?
    public var model: String
    public var thinkingLevel: String?
    public var isStreaming: Bool
    public var isCompacting: Bool = false
    public var pendingMessageCount: Int = 0
    public var messages: [Message]
    public var usage: Usage
    public var contextTokens: Int
    public var stats: RunStats
}

public struct CompactOutcome: Sendable {
    public var summary: String
    public var tokensBefore: Int
    public var estimatedTokensAfter: Int
    /// Context added while it summarized (`AgentThread.addContext`), which joined the conversation after the summary.
    public var context: [ThreadContext] = []
}

/// Context a host adds to a thread without starting a turn (`AgentThread.addContext`), as another agent's report: the model
/// reads `text` as a user message from then on. `customType`, `details` and `display` are the host's labels for it, which
/// the RPC server shows as a custom message.
public struct ThreadContext: Sendable, Equatable {
    public var text: String
    public var customType: String
    public var details: JSONValue?
    public var display: Bool

    public init(text: String, customType: String, details: JSONValue? = nil, display: Bool = false) {
        self.text = text
        self.customType = customType
        self.details = details
        self.display = display
    }
}

/// What should happen to input that arrives while a run is in flight.
public enum ThreadStreamingBehavior: String, Sendable {
    /// Delivered to the running loop, after the tool batch it is on, before the next request.
    case steer
    /// Held back and run on its own, once the run in flight settles.
    case queue
}

public enum ThreadError: Error, Equatable {
    /// Compaction needs a still conversation; a run in flight owns the history.
    case busy
}

public enum ThreadEvent: Sendable {
    case runStarted
    case turnStarted
    /// A user message entered the conversation: the prompt that starts a run, a queued one, or a steer the loop took.
    case userMessage(Message)
    /// Context the host added (`AgentThread.addContext`) entered the conversation: after a tool batch, or as the run ended.
    case contextAdded(ThreadContext)
    case textDelta(String)
    case reasoningDelta(String)
    case toolCallStarted(index: Int, id: String, name: String)
    case toolCallDelta(index: Int, fragment: String)
    case toolCallFinished(index: Int, call: ToolCall)
    case assistantMessage(AssistantTurn, Usage?)
    case toolStarted(ToolCall)
    /// Output a running tool published mid-call, in the order it was emitted.
    case toolOutput(callID: String, chunk: String)
    case toolFinished(ToolMessage)
    case compactionStarted
    case compactionFinished(tokensAfter: Int)
    /// What is still waiting to be delivered, sent whenever either queue changes.
    case queueChanged(steering: [String], followUp: [String])
    case runFinished(RunResult)
    case settled(aborted: Bool)
    case failed(RunFailure)
    case sessionWriteFailed(String)
}

/// One conversation with its own model, history and session file. The RPC server
/// and any embedding app drive this; it never touches stdio itself.
public final class AgentThread: @unchecked Sendable {
    private let lock = NSLock()
    private var history: [Message] {
        didSet { cachedMessageCounts = nil }
    }
    private var cachedMessageCounts: MessageCounts?
    private var modelID: String
    private var thinking: String?
    private var runID: UUID?
    private var running: Bool { runID != nil }
    private var activeRun: Task<Void, Never>?
    private var compacting = false
    private var stopRequested = false
    private var autoCompaction = true
    /// Input for the run in flight, drained by its loop between tool batches.
    private var steeringQueue: [String] = []
    /// Prompts that get a run of their own after the current one settles.
    private var followUpQueue: [String] = []
    /// Context waiting for the run in flight (or a compaction) to reach a point where it can join.
    private var contextQueue: [ThreadContext] = []
    /// Context the loop has taken and not yet reported, in order.
    private var contextTaken: [ThreadContext] = []
    /// The live stream of the run in flight, so input from another task can report
    /// a queue change to whoever is watching it.
    private var sink: AsyncStream<ThreadEvent>.Continuation?
    private var usage = Usage()
    private var contextTokens = 0
    private var lastStats = RunStats()

    private let provider: any ChatProvider
    // The cached stream sees only unchanged envelopes and append-only history.
    private var appendOnlyProvider: (any ChatProvider)?
    private var tools: [any Tool]
    private var systemPrompt: String
    private var toolGate: ToolGate?
    private let maxTurns: Int
    private let compaction: CompactionPolicy?
    private let outputStore: ToolOutputStore?
    private let session: SessionStore?
    private let sessionID: String
    public let stopFlag: StopFlag

    public init(
        sessionID: String,
        session: SessionStore? = nil,
        messages: [Message] = [],
        model: String,
        thinkingLevel: String? = nil,
        provider: any ChatProvider,
        tools: [any Tool],
        systemPrompt: String = AgentLoop.defaultSystemPrompt,
        maxTurns: Int = 25,
        compaction: CompactionPolicy? = nil,
        outputStore: ToolOutputStore? = nil,
        stopFlag: StopFlag = StopFlag()
    ) {
        self.sessionID = sessionID
        self.session = session
        self.history = session?.initial.context ?? messages
        self.modelID = model
        self.thinking = thinkingLevel
        self.provider = provider
        self.tools = tools
        self.systemPrompt = systemPrompt
        self.maxTurns = maxTurns
        self.compaction = compaction
        self.outputStore = outputStore
        self.stopFlag = stopFlag
    }

    /// Tools registered after the thread started apply to the next run, which is
    /// how a host adds its own tools over the wire.
    public func addTools(_ extra: [any Tool], replacing replacement: (any Tool)? = nil) {
        lock.lock()
        if let replacement, let i = tools.firstIndex(where: { $0.name == replacement.name }) {
            tools[i] = replacement
        }
        tools.append(contentsOf: extra)
        appendOnlyProvider = nil
        lock.unlock()
    }

    /// The system prompt of the runs that start after this.
    public func setSystemPrompt(_ prompt: String) {
        lock.lock()
        systemPrompt = prompt
        appendOnlyProvider = nil
        lock.unlock()
    }

    /// What is asked before each tool call of the runs that start after this; nil asks nothing.
    public func setToolGate(_ gate: ToolGate?) {
        lock.lock()
        toolGate = gate
        lock.unlock()
    }

    public func currentTools() -> [any Tool] {
        lock.lock()
        defer { lock.unlock() }
        return tools
    }

    package struct MessageCounts: Sendable {
        package var user = 0
        package var assistant = 0
        package var toolResults = 0
    }

    public func snapshot() -> ThreadSnapshot {
        lock.withLock { snapshotLocked() }
    }

    /// RPC can poll the same history many times. Count only on demand, and
    /// take the counts and metadata from the same revision under the lock.
    package func snapshotWithMessageCounts() -> (ThreadSnapshot, MessageCounts) {
        lock.withLock {
            if let counts = cachedMessageCounts { return (snapshotLocked(), counts) }
            var counts = MessageCounts()
            for message in history {
                switch message {
                case .user, .userImages: counts.user += 1
                case .assistant: counts.assistant += 1
                case .tool: counts.toolResults += 1
                }
            }
            cachedMessageCounts = counts
            return (snapshotLocked(), counts)
        }
    }

    private func snapshotLocked() -> ThreadSnapshot {
        ThreadSnapshot(
            sessionID: sessionID,
            sessionFile: session?.url,
            model: modelID,
            thinkingLevel: thinking,
            isStreaming: running,
            isCompacting: compacting,
            pendingMessageCount: steeringQueue.count + followUpQueue.count,
            messages: history,
            usage: usage,
            contextTokens: contextTokens,
            stats: lastStats
        )
    }

    public func messages() -> [Message] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func setModel(_ id: String) {
        lock.lock()
        modelID = id
        appendOnlyProvider = nil
        lock.unlock()
    }

    public func setAutoCompaction(_ enabled: Bool) {
        lock.lock()
        autoCompaction = enabled
        lock.unlock()
    }

    public var autoCompactionEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return autoCompaction
    }

    public func setThinkingLevel(_ level: String?) {
        lock.lock()
        thinking = level
        appendOnlyProvider = nil
        lock.unlock()
    }

    public func abort() { abort(run: nil) }

    private func abort(run expected: UUID?) {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard expected == nil || runID == expected else { return nil }
            stopRequested = true
            stopFlag.stop()
            return activeRun
        }
        task?.cancel()
    }

    /// Adds input the run in flight should pick up between tool batches. Returns
    /// false when nothing is running, so the caller can send it as a prompt instead.
    public func steer(_ text: String) -> Bool {
        lock.lock()
        guard running else {
            lock.unlock()
            return false
        }
        steeringQueue.append(text)
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        sink?.yield(event)
        return true
    }

    /// Adds a prompt that runs after the current run settles. Returns false when
    /// the thread is idle and the caller should send it directly.
    public func enqueue(_ text: String) -> Bool {
        lock.lock()
        guard running else {
            lock.unlock()
            return false
        }
        followUpQueue.append(text)
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        sink?.yield(event)
        return true
    }

    /// Adds context the model reads from then on, without starting a turn, as pi's `sendMessage` without a turn does.
    /// On an idle thread it joins the conversation now and is saved, and the return is true. While a run is in flight
    /// it joins after the run's next tool batch, or when the run ends, whichever is first, and arrives as
    /// `.contextAdded` on that run's stream; during a compaction it joins after the summary (`CompactOutcome.context`).
    public func addContext(_ context: ThreadContext) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !running, !compacting else {
            contextQueue.append(context)
            return false
        }
        let message = Message.user(context.text)
        history.append(message)
        try? session?.record(.contextMessage(message))
        return true
    }

    /// Drops everything still waiting. Steering the loop has already taken cannot
    /// be recalled: it is part of the conversation from then on.
    public func clearQueue() {
        lock.lock()
        steeringQueue.removeAll()
        followUpQueue.removeAll()
        let sink = self.sink
        lock.unlock()
        sink?.yield(.queueChanged(steering: [], followUp: []))
    }

    public func queues() -> (steering: [String], followUp: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (steeringQueue, followUpQueue)
    }

    /// Runs one prompt to completion, emitting the conversation as it goes.
    /// Follow-ups queued while it runs get a run of their own inside the same
    /// stream, so `.settled` still arrives once, after the last of them.
    public func send(_ text: String, images: [ImageAttachment] = []) -> AsyncStream<ThreadEvent> {
        AsyncStream { continuation in
            lock.lock()
            if running || compacting {
                lock.unlock()
                continuation.yield(.failed(.invalidInput("the thread is busy")))
                continuation.finish()
                return
            }
            let id = UUID()
            runID = id
            stopRequested = false
            stopFlag.reset()
            let firstMessage: Message = images.isEmpty
                ? .user(text)
                : .userImages(text: text, images: images)
            history.append(firstMessage)
            sink = continuation
            lock.unlock()

            Task {
                // One pass per prompt: the caller's, then whatever was queued while
                // a run was in flight.
                var prompt: Message? = firstMessage
                while let current = prompt {
                    continuation.yield(.runStarted)
                    continuation.yield(.turnStarted)
                    continuation.yield(.userMessage(current))
                    self.save(.userMessage(current), to: continuation)

                    let (base, config, tools, scoped) = lock.withLock {
                        appendOnlyProvider = (provider as? any RunScopedChatProvider)?
                            .forAppendOnlyRun(reusing: appendOnlyProvider)
                        var config = AgentConfig(
                            model: modelID, systemPrompt: systemPrompt, maxTurns: maxTurns,
                            thinkingLevel: thinking, compaction: autoCompaction ? compaction : nil,
                            outputStore: outputStore
                        )
                        config.toolGate = toolGate
                        return (history, config, self.tools, appendOnlyProvider)
                    }
                    let run = AgentLoop.start(
                        messages: base,
                        provider: self.provider,
                        tools: tools,
                        config: config,
                        steering: { self.takeSteering() },
                        context: { self.takeContext() },
                        session: self.session,
                        shouldStop: { self.isStopped },
                        initialRunProvider: scoped
                    )
                    let alreadyStopped = lock.withLock {
                        activeRun = run.task
                        return stopRequested
                    }
                    if alreadyStopped { run.task.cancel() }

                    for await event in run.events {
                        switch event {
                        case .textDelta(let delta):
                            continuation.yield(.textDelta(delta))
                        case .reasoningDelta(let delta):
                            continuation.yield(.reasoningDelta(delta))
                        case .assistantToolCallStarted(let index, let id, let name):
                            continuation.yield(.toolCallStarted(index: index, id: id, name: name))
                        case .assistantToolCallDelta(let index, let fragment):
                            continuation.yield(.toolCallDelta(index: index, fragment: fragment))
                        case .assistantToolCallFinished(let index, let call):
                            continuation.yield(.toolCallFinished(index: index, call: call))
                        case .turn(let turn, let turnUsage):
                            self.record([.assistant(turn)], usage: turnUsage)
                            continuation.yield(.assistantMessage(turn, turnUsage))
                        case .toolStarted(let call):
                            continuation.yield(.toolStarted(call))
                        case .toolOutput(let callID, let chunk):
                            continuation.yield(.toolOutput(callID: callID, chunk: chunk))
                        case .userMessage(let message):
                            self.record([message], usage: nil)
                            continuation.yield(.userMessage(message))
                        case .contextMessage(let message):
                            self.record([message], usage: nil)
                            if let context = self.reportTaken() { continuation.yield(.contextAdded(context)) }
                        case .toolFinished(let message):
                            self.record([.tool(message)], usage: nil)
                            continuation.yield(.toolFinished(message))
                        case .compactionStarted:
                            continuation.yield(.compactionStarted)
                        case .compactionFinished(let tokensAfter, let context):
                            if let context { self.replaceHistory(context); self.setContextTokens(tokensAfter) }
                            continuation.yield(.compactionFinished(tokensAfter: tokensAfter))
                        case .retry:
                            break
                        case .sessionWriteFailed(let message):
                            continuation.yield(.sessionWriteFailed(message))
                        case .finished(let runResult):
                            self.settle(runResult, base: base)
                            continuation.yield(.runFinished(runResult))
                            if let failure = runResult.failure {
                                continuation.yield(.failed(failure))
                            }
                        }
                    }
                    prompt = self.advanceOrSettle(to: continuation)
                }
                continuation.finish()
            }
            continuation.onTermination = { reason in
                guard case .cancelled = reason else { return }
                // Keep consuming the cancelled loop so history is settled even when the caller leaves.
                self.abort(run: id)
            }
        }
    }

    /// Replaces older model context with a summary, without dropping the transcript.
    public func compact(instructions: String?) async throws -> CompactOutcome {
        guard beginCompacting() else { throw ThreadError.busy }
        defer { endCompacting() }
        let state = snapshot()
        let current = state.messages
        let policy = CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4)
        let result = try await Compactor.summarize(
            current,
            provider: provider,
            config: AgentConfig(model: state.model, thinkingLevel: state.thinkingLevel),
            policy: policy,
            instructions: instructions
        )
        let after = Compactor.estimatedTokens(result.messages)
        if !result.summary.isEmpty { try session?.checkpoint(result.messages) }
        replaceHistory(result.messages)
        setContextTokens(after)
        return CompactOutcome(
            summary: result.summary.isEmpty
                ? "the conversation was left as it was (\(current.count) messages)"
                : result.summary,
            tokensBefore: state.contextTokens,
            estimatedTokensAfter: after,
            context: flushContext()
        )
    }

    private func beginCompacting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !running, !compacting else { return false }
        compacting = true
        return true
    }

    private func endCompacting() {
        lock.lock()
        compacting = false
        lock.unlock()
    }

    /// Context that waited for a compaction joins the conversation after it.
    private func flushContext() -> [ThreadContext] {
        lock.withLock {
            let waiting = contextQueue
            contextQueue.removeAll()
            for context in waiting {
                let message = Message.user(context.text)
                history.append(message)
                try? session?.record(.contextMessage(message))
            }
            return waiting
        }
    }

    /// Hands the loop the context waiting for it, after a tool batch.
    private func takeContext() -> [String] {
        lock.withLock {
            guard !stopRequested, !contextQueue.isEmpty else { return [] }
            let taken = contextQueue
            contextQueue.removeAll()
            contextTaken.append(contentsOf: taken)
            return taken.map(\.text)
        }
    }

    /// The labels of the next context the loop has appended.
    private func reportTaken() -> ThreadContext? {
        lock.withLock { contextTaken.isEmpty ? nil : contextTaken.removeFirst() }
    }

    private func setContextTokens(_ tokens: Int) {
        lock.lock()
        contextTokens = tokens
        lock.unlock()
    }

    private func replaceHistory(_ messages: [Message]) {
        lock.lock()
        history = messages
        appendOnlyProvider = nil
        contextTokens = 0
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private func record(_ messages: [Message], usage turnUsage: Usage?) {
        lock.lock()
        history.append(contentsOf: messages)
        if let turnUsage {
            self.usage.inputTokens += turnUsage.inputTokens
            self.usage.outputTokens += turnUsage.outputTokens
            self.usage.cacheHitTokens += turnUsage.cacheHitTokens
            contextTokens = turnUsage.inputTokens
        }
        lock.unlock()
    }

    private func settle(_ result: RunResult, base: [Message]) {
        var finalHistory = result.conversation.isEmpty ? base + result.newMessages : result.conversation
        if let turn = SessionStore.abortedTurn(result) { SessionStore.markAborted(turn, in: &finalHistory) }
        lock.withLock {
            history = finalHistory
            if result.failure != nil { appendOnlyProvider = nil }
            lastStats = result.stats
        }
    }

    /// Hands the loop the input typed while it works, emptying the queue. Called
    /// from the loop's own task between tool batches, so it never waits on the
    /// stream's reader.
    private func takeSteering() -> [String] {
        lock.lock()
        guard !stopRequested, !steeringQueue.isEmpty else {
            lock.unlock()
            return []
        }
        let taken = steeringQueue
        steeringQueue.removeAll()
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        sink?.yield(event)
        return taken
    }

    /// Queue selection and going idle must share a lock. Otherwise an input
    /// can be accepted after the last queue check but before the run ends.
    private func advanceOrSettle(to continuation: AsyncStream<ThreadEvent>.Continuation) -> Message? {
        lock.lock()
        activeRun = nil
        // Context the run never reached a tool batch for joins now, ahead of whatever runs next, and starts nothing.
        let joining = contextQueue
        contextQueue.removeAll()
        for context in joining {
            let message = Message.user(context.text)
            history.append(message)
            do { try session?.record(.contextMessage(message)) }
            catch { continuation.yield(.sessionWriteFailed(error.localizedDescription)) }
        }
        for context in joining { continuation.yield(.contextAdded(context)) }
        if !stopRequested, !followUpQueue.isEmpty || !steeringQueue.isEmpty {
            // A steer that arrived after the last turn can start a new run.
            let next = Message.user(followUpQueue.isEmpty ? steeringQueue.removeFirst() : followUpQueue.removeFirst())
            history.append(next)
            let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
            lock.unlock()
            continuation.yield(event)
            return next
        }
        let aborted = stopRequested
        runID = nil
        sink = nil
        lock.unlock()
        continuation.yield(.settled(aborted: aborted))
        return nil
    }

    private func save(_ event: AgentEvent, to sink: AsyncStream<ThreadEvent>.Continuation) {
        do { try session?.record(event) }
        catch { sink.yield(.sessionWriteFailed(error.localizedDescription)) }
    }
}
