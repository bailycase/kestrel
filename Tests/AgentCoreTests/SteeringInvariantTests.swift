import Foundation
import Testing
@testable import AgentCore

/// A scripted provider that pauses before each answer, so a caller has a real
/// window to steer or queue while the run is in flight.
final class StepCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var index = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = index
        index += 1
        return current
    }
}

struct PacedProvider: ChatProvider {
    let steps: [ScriptedProvider.Step]
    let delay: UInt64
    private let counter = StepCounter()

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, any Error> {
        AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(nanoseconds: delay)
                let index = counter.next()
                let step = index < steps.count ? steps[index] : .turn(AssistantTurn(text: "(end of script)"))
                for event in step.events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }
}

@Suite("Steering invariants")
struct SteeringInvariantTests {
    private func seeds() -> Int {
        Int(ProcessInfo.processInfo.environment["HARNESS_INVARIANT_SEEDS"] ?? "10") ?? 10
    }

    private func userTexts(_ messages: [Message]) -> [String] {
        messages.compactMap { message in
            if case .user(let text) = message { return text }
            return nil
        }
    }

    @Test func acceptedSteersAndFollowUpsAppearExactlyOnce() async throws {
        for seed in 1...seeds() {
            var random = SeededGenerator(seed: UInt64(seed))
            let steers = (0..<Int.random(in: 0...3, using: &random)).map { "steer \($0)" }
            let followUps = (0..<Int.random(in: 0...2, using: &random)).map { "follow \($0)" }
            let turns = Int.random(in: 1...3, using: &random)

            var steps: [ScriptedProvider.Step] = []
            for turn in 0..<turns {
                steps.append(.turn(AssistantTurn(
                    toolCalls: [ToolCall(id: "c\(turn)", name: "echo", arguments: "{}")],
                    finishReason: .toolCalls
                )))
            }
            steps.append(.turn(AssistantTurn(text: "done")))
            // Each follow-up starts a fresh run and needs its own answer.
            for index in 0..<followUps.count {
                steps.append(.turn(AssistantTurn(text: "follow answer \(index)")))
            }

            let thread = AgentThread(
                sessionID: "steer-\(seed)",

                model: "m",
                provider: PacedProvider(steps: steps, delay: 60_000_000),
                tools: [EchoTool()]
            )
            let stream = thread.send("go")
            let consumer = Task { for await _ in stream {} }

            var acceptedSteers: [String] = []
            for steer in steers {
                if thread.steer(steer) { acceptedSteers.append(steer) }
            }
            var acceptedFollowUps: [String] = []
            for follow in followUps {
                if thread.enqueue(follow) { acceptedFollowUps.append(follow) }
            }
            _ = await consumer.value

            let texts = userTexts(thread.messages())
            for steer in acceptedSteers {
                let count = texts.filter { $0 == steer }.count
                #expect(count == 1, "seed \(seed): steer appeared \(count) times")
            }
            for follow in followUps {
                let count = texts.filter { $0 == follow }.count
                #expect(count == 1, "seed \(seed): follow-up appeared \(count) times")
            }
            let deliveredSteers = texts.filter { acceptedSteers.contains($0) }
            #expect(deliveredSteers == Array(acceptedSteers.prefix(deliveredSteers.count)),
                    "seed \(seed): steers out of order")
            let deliveredFollows = texts.filter { acceptedFollowUps.contains($0) }
            #expect(deliveredFollows == acceptedFollowUps, "seed \(seed): follow-ups out of order")
        }
    }
}
