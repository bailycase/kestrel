import Foundation
import Testing
@testable import AgentCore

/// Deterministic so a failure reproduces: same seed, same sequence.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

@Suite("Session invariants")
struct SessionInvariantTests {

    @Test func randomRunsKeepEveryResultPaired() async {
        for seed in 1...15 {
            var random = SeededGenerator(seed: UInt64(seed))
            var steps: [ScriptedProvider.Step] = []
            var calls = 0
            for _ in 0..<Int.random(in: 1...5, using: &random) {
                if Bool.random(using: &random) {
                    calls += 1
                    steps.append(.turn(AssistantTurn(
                        toolCalls: [ToolCall(id: "c\(calls)", name: "echo", arguments: "{}")],
                        finishReason: .toolCalls
                    ), usage: Usage(inputTokens: 5_000, outputTokens: 10)))
                } else {
                    steps.append(.turn(AssistantTurn(text: "answer \(calls)")))
                }
            }
            let provider = ScriptedProvider(steps)
            let config = AgentConfig(
                model: "m",
                compaction: Bool.random(using: &random)
                    ? CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 2)
                    : nil
            )
            var result: RunResult?
            for await event in AgentLoop.run(
                messages: [.user("go")], provider: provider, tools: [EchoTool()], config: config
            ) {
                if case .finished(let finished) = event { result = finished }
            }
            guard let result else {
                Issue.record("seed \(seed): no result")
                continue
            }
            var seen = Set<String>()
            for message in result.conversation {
                switch message {
                case .assistant(let turn):
                    for call in turn.toolCalls { seen.insert(call.id) }
                case .tool(let output):
                    #expect(seen.contains(output.callID), "seed \(seed): orphan \(output.callID)")
                default:
                    break
                }
            }
        }
    }
}
