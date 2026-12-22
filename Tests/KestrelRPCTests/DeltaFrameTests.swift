import Foundation
import Testing
@testable import KestrelRPC

struct DeltaFrameTests {
    @Test func streamedDeltasMatchHostEnvelope() throws {
        for kind in [Output.Delta.text, .thinking, .tool] {
            for value in ["", "quote \" newline\n slash / 🦉", "\u{00}\t\\", String(repeating: "abc", count: 5000)] {
                let encoded = try kind.frame(index: 12, value: value)
                #expect(!encoded.contains(0x0A))
                let expected: [String: Any] = ["type": "message_update", "assistantMessageEvent": ["type": kind.rawValue, "contentIndex": 12, "delta": value] as [String: Any]]
                #expect(encoded == (try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])))
            }
        }
    }
}
