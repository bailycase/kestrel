import Testing
@testable import AgentCore

struct ProviderRouteTests {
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
