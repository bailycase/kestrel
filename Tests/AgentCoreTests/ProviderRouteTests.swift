import Testing
@testable import AgentCore

struct ProviderRouteTests {
    @Test func goUsesOnlyItsOwnKeyAndConversation() throws {
        let env = ["OPENCODE_API_KEY": "go-test", "HARNESS_API_KEY": "other", "HARNESS_BASE_URL": "https://example.org"]
        let route = try ProviderRoute(name: "opencode-go", base: nil, key: nil, environment: env)
        #expect(route.key == "go-test")
        #expect(throws: ProviderRoute.Invalid.self) {
            try ProviderRoute(name: "opencode-go", base: "https://example.org", key: nil, environment: env)
        }
        var go = OpenAIProvider(baseURL: route.endpoint, apiKey: route.key, providerID: route.id)
        go.promptCacheKey = "session-123"
        go.promptCacheRetention = .none
        let chat = ChatRequest(model: "fixture", messages: [.user("test")])
        let request = try go.makeURLRequest(chat)
        #expect(request.url?.absoluteString == "https://opencode.ai/inference/go/openai/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer go-test")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Kestrel/1")
        #expect(request.value(forHTTPHeaderField: "x-opencode-session") == "session-123")
        let other = OpenAIProvider(apiKey: "other")
        #expect(try other.makeURLRequest(chat).value(forHTTPHeaderField: "x-opencode-session") == nil)
    }
    @Test func endpointCredentialsAreScoped() throws {
        let env = ["DEEPSEEK_API_KEY":"deep", "KIMI_API_KEY":"moon", "OPENAI_API_KEY":"api"]
        #expect(try ProviderRoute(name:nil,base:nil,key:nil,environment:env).key == "deep")
        #expect(try ProviderRoute(name:"kimi",base:"https://api.moonshot.ai/v1",key:nil,environment:env).key == "moon")
        #expect(try ProviderRoute(name:"kimi",base:"https://other.example/v1",key:nil,environment:env).key.isEmpty)
        #expect(try ProviderRoute(name:nil,base:"https://other.example/v1",key:"explicit",environment:env).key == "explicit")
        for base in ["http://other.example", "https://key@other.example", "not-a-url"] {
            #expect(throws: ProviderRoute.Invalid.self) { try ProviderRoute(name:nil,base:base,key:nil,environment:env) }
        }
    }
}
