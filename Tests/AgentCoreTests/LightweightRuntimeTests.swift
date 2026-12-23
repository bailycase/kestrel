import Testing
@testable import AgentCore

struct LightweightRuntimeTests {
    @Test func multibyteResultsUseCharactersNotBytesForClipping() {
        let family = "👩‍👩‍👧‍👧"
        let limits = ContextTrim.Limits("500,55,33,8,20")
        let text = String(repeating: family, count: 2000)
        let messages: [Message] = [.tool(.init(callID: "a", name: "read", content: text, isError: false))]
        #expect(ContextTrim.trim(messages, before: 0, limits: limits) == messages)
        let big: [Message] = [.tool(.init(callID: "b", name: "read", content: text + family, isError: false))]
        #expect(ContextTrim.trim(big, before: 0, limits: limits) != big)
    }
}
