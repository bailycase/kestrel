<p align="center">
  <img src="branding/kestrel.png" width="144" alt="Kestrel logo">
</p>

<h1 align="center">Kestrel</h1>

<p align="center"><em>Small but mighty.</em></p>

Kestrel is a lightweight coding agent for macOS, written in Swift. It reads and edits files, runs commands, and answers questions in your terminal. You can also [embed it in a Swift app](docs/rpc.md#embedding).

## Quick start

Build from the repository root with Swift 6 on macOS 13 or later.

```sh
swift build -c release --product kestrel
```

With `DEEPSEEK_API_KEY` set, ask a question or start an interactive session.

```sh
.build/release/kestrel "How is this project organized?"
.build/release/kestrel --tui
```

You can also use an eligible [ChatGPT plan](docs/providers.md#use-your-chatgpt-plan), [Anthropic](docs/providers.md#use-anthropic-models), or [another provider](docs/providers.md).

> Kestrel runs tools with your user permissions, without approval prompts. It can change files outside the working directory.

## Documentation

- [Providers and authentication](docs/providers.md)
- [Command line and sessions](docs/cli.md)
- [Tools, Codemode, and MCP](docs/tools.md)
- [RPC and Swift integration](docs/rpc.md)
- [Architecture and testing](docs/development.md)
