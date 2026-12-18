import Foundation
import Testing
@testable import AgentCore

final class ThreadBoxForTests: @unchecked Sendable {
    var thread: AgentThread?
}

struct AbortingTool: Tool {
    let name = "abort_now"
    let description = "Stops the run from inside a tool call."
    let parameters: JSONValue = .object(["type": .string("object")])
    let box: ThreadBoxForTests

    func call(arguments: JSONValue) async throws -> ToolOutput {
        box.thread?.abort()
        return .text("aborting")
    }
}

@Suite("Thread resume invariants")
struct ThreadResumeInvariantTests {
    private func seeds() -> Int {
        Int(ProcessInfo.processInfo.environment["HARNESS_INVARIANT_SEEDS"] ?? "20") ?? 20
    }

    @Test func aSettledThreadReplaysFromItsSession() async throws {
        for seed in 1...seeds() {
            var random = SeededGenerator(seed: UInt64(seed))
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("thread-invariants-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("session.harness-session")

            var steps: [ScriptedProvider.Step] = []
            var calls = 0
            for _ in 0..<Int.random(in: 1...4, using: &random) {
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

            let aborts = Bool.random(using: &random)
            if aborts {
                steps.append(.turn(AssistantTurn(
                    toolCalls: [ToolCall(id: "abort", name: "abort_now", arguments: "{}")],
                    finishReason: .toolCalls
                ), usage: Usage(inputTokens: 5_000, outputTokens: 10)))
            }

            let compaction = Bool.random(using: &random)
                ? CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 2)
                : nil
            let box = ThreadBoxForTests()
            let thread = AgentThread(
                sessionID: "s\(seed)",
                session: try SessionStore(url: url, id: "s\(seed)", workingDirectory: url.deletingLastPathComponent()),
                model: "m",
                provider: ScriptedProvider(steps),
                tools: [EchoTool(), AbortingTool(box: box)],
                compaction: compaction
            )
            box.thread = thread
            for await _ in thread.send("go") {}

            let expected = thread.messages()
            let replayed = try SessionStore.read(at: url).context
            #expect(replayed == expected, "seed \(seed): resume diverged")

            var seen = Set<String>()
            for message in replayed {
                switch message {
                case .assistant(let turn):
                    for call in turn.toolCalls { seen.insert(call.id) }
                case .tool(let result):
                    #expect(seen.contains(result.callID), "seed \(seed): orphan \(result.callID)")
                default:
                    break
                }
            }
        }
    }
}
