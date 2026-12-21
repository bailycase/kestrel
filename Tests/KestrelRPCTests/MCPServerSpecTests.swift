import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

@Suite("MCP server specs")
struct MCPServerSpecTests {
    private let cwd = URL(fileURLWithPath: "/work/project")

    @Test func placeholdersInEnvAndHeadersReadTheEnvironment() throws {
        let environment = ["VAULT_TOKEN": "s3cret", "REGION": "eu", "EMPTY": ""]
        let stdio = try MCPServerSpec.parse(#"{"name":"vault","command":["vault-mcp","--region","${REGION}"],"env":{"TOKEN":"${VAULT_TOKEN}","MODE":"${MODE:-read}","BLANK":"${EMPTY:-none}","LITERAL":"$HOME ${} ${1X} ${UNCLOSED"}}"#,
                                            cwd: cwd, environment: environment)
        // The command's words are used as given: only env and headers are expanded.
        #expect(stdio.transport == .stdio(command: ["vault-mcp", "--region", "${REGION}"],
                                          environment: ["TOKEN": "s3cret", "MODE": "read", "BLANK": "none", "LITERAL": "$HOME ${} ${1X} ${UNCLOSED"],
                                          cwd: nil))
        #expect(stdio.name == "vault")

        let http = try MCPServerSpec.parse(#"{"name":"notes","url":"https://example.org/mcp","headers":{"Authorization":"Bearer ${VAULT_TOKEN}"}}"#,
                                           cwd: cwd, environment: environment)
        #expect(http.transport == .http(url: URL(string: "https://example.org/mcp")!, headers: ["Authorization": "Bearer s3cret"]))
        let address = try MCPServerSpec.parse(#"{"name":"notes","url":"https://${REGION}.example.org/mcp?key=${VAULT_TOKEN}"}"#, cwd: cwd, environment: environment)
        #expect(address.transport == .http(url: URL(string: "https://eu.example.org/mcp?key=s3cret")!, headers: [:]))
    }

    @Test func aMissingVariableFailsTheServerNamingTheVariableAndNoValue() {
        let raw = #"{"name":"vault","url":"https://example.org/mcp","headers":{"Authorization":"Bearer ${VAULT_TOKEN}","X-Other":"${OTHER}"}}"#
        do {
            _ = try MCPServerSpec.parse(raw, cwd: cwd, environment: ["OTHER": "s3cret"])
            Issue.record("a missing variable should fail the server")
        } catch {
            #expect(error.description == "${VAULT_TOKEN} is not set")
            #expect(!error.description.contains("s3cret"))
        }
        #expect(MCPServerSpec.label(raw) == "vault", "the server is named by its name, never its address")
    }

    @Test func anAllowListOffersOnlyTheNamedToolsAndATimeoutAndFolderAreTheServersOwn() throws {
        let spec = try MCPServerSpec.parse(#"{"name":"vault","command":["vault-mcp"],"cwd":"tools","tools":["read","list"],"timeout":12}"#,
                                           cwd: cwd, environment: [:])
        #expect(spec.offers("read") && spec.offers("list") && !spec.offers("delete"))
        #expect(spec.timeout == 12)
        #expect(spec.transport == .stdio(command: ["vault-mcp"], environment: [:], cwd: URL(fileURLWithPath: "/work/project/tools")))
        let open = try MCPServerSpec.parse(#"{"name":"vault","command":["vault-mcp"]}"#, cwd: cwd, environment: [:])
        #expect(open.offers("delete"), "without a list, every tool is offered")
        let none = try MCPServerSpec.parse(#"{"name":"vault","command":["vault-mcp"],"tools":[]}"#, cwd: cwd, environment: [:])
        #expect(!none.offers("read"))
    }

    @Test func plainCommandLinesAndArraysStayAsTheyWere() throws {
        #expect(try MCPServerSpec.parse("server --flag ${X}", cwd: cwd, environment: [:]).transport
                == .stdio(command: ["server", "--flag", "${X}"], environment: [:], cwd: nil))
        #expect(try MCPServerSpec.parse(#"["/a path/server","--flag"]"#, cwd: cwd, environment: [:]).transport
                == .stdio(command: ["/a path/server", "--flag"], environment: [:], cwd: nil))
    }

    @Test func aServerTheHostSignsInToSaysSo() throws {
        let spec = try MCPServerSpec.parse(#"{"name":"acme","url":"https://example.org/mcp","auth":"host","headers":{"X-Team":"web"}}"#,
                                           cwd: cwd, environment: [:])
        #expect(spec.hostSignIn && spec.transport == .http(url: URL(string: "https://example.org/mcp")!, headers: ["X-Team": "web"]))
        #expect(try !MCPServerSpec.parse(#"{"name":"acme","url":"https://example.org/mcp"}"#, cwd: cwd, environment: [:]).hostSignIn)
    }

    /// Every tool but those `exclude` names is offered; in a read-only step every tool is offered and a write is refused.
    @Test func anExcludedToolIsNotOfferedAndAWriteIsRefusedWhereTheServerIsReadOnly() throws {
        let spec = try MCPServerSpec.parse(#"{"name":"files","command":["files-mcp"],"exclude":["delete"]}"#, cwd: cwd, environment: [:])
        #expect(spec.offers("read") && !spec.offers("delete"))
        #expect(spec.refusal(MCPTool(name: "write", description: "", inputSchema: .object([:])), as: "mcp__files__write") == nil)

        let unnamed = try MCPServerSpec.parse(#"{"name":"tracker","command":["t"],"readOnly":{"reason":"{tool} writes; not in this step."}}"#, cwd: cwd, environment: [:])
        let lookup = MCPTool(name: "lookup", description: "", inputSchema: .object([:]), readOnly: true)
        let post = MCPTool(name: "post", description: "", inputSchema: .object([:]))
        #expect(unnamed.refusal(lookup, as: "mcp__tracker__lookup") == nil, "a tool the server marks read-only runs")
        #expect(unnamed.refusal(post, as: "mcp__tracker__post") == "mcp__tracker__post writes; not in this step.")

        let named = try MCPServerSpec.parse(#"{"name":"tracker","command":["t"],"readOnly":{"writes":["mcp__tracker__create_*"],"reason":"no"}}"#, cwd: cwd, environment: [:])
        #expect(named.refusal(MCPTool(name: "create-issue", description: "", inputSchema: .object([:]), readOnly: true), as: "mcp__tracker__create-issue") == "no",
                "a named write is one whatever the server says, matched on its name with - read as _")
        #expect(named.refusal(post, as: "mcp__tracker__post") == nil, "with writes named, only those are")
        #expect(MCPServerSpec.matches("mcp__a__b_c", pattern: "mcp__a__*_c") && !MCPServerSpec.matches("mcp__a__b", pattern: "mcp__a__c*"))
        #expect(MCPServerSpec.matches("mcp__a__x", pattern: "*") && MCPServerSpec.matches("mcp__a__b", pattern: "mcp__a__b"))
    }

    @Test func aMalformedServerIsRefusedWithWhatIsWrong() {
        for (raw, problem) in [(#"{"name":"a b","command":["x"]}"#, "a name is letters, digits, - and _"),
                               (#"{"name":"a","url":"ftp://example.org"}"#, "the url is not an http or https address"),
                               (#"{"name":"a"}"#, "it needs a \"command\" (a list of words) or a \"url\""),
                               (#"{"name":"a","command":["x"],"tools":"read"}"#, "\"tools\" is a list of tool names"),
                               (#"{"name":"a","command":["x"],"env":{"N":1}}"#, "\"env\" maps names to strings"),
                               (#"{"name":"a","command":["x"],"auth":"host"}"#, "\"auth\" is for a server with a url"),
                               (#"{"url":"https://example.org/mcp","auth":"host"}"#, "\"auth\" is \"host\", for a named server the host signs in to"),
                               (#"{"name":"a","url":"https://example.org/mcp","auth":"oauth"}"#, "\"auth\" is \"host\", for a named server the host signs in to"),
                               (#"{"name":"a","command":["x"],"exclude":"drop"}"#, "\"exclude\" is a list of tool names"),
                               (#"{"name":"a","command":["x"],"readOnly":{"writes":["x"]}}"#, "\"readOnly\" is {\"writes\":[…],\"reason\":\"…\"}")] {
            #expect(throws: MCPServerSpec.Problem(description: problem)) { try MCPServerSpec.parse(raw, cwd: cwd, environment: [:]) }
        }
    }
}
