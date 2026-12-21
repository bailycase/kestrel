# Architecture and testing

[Kestrel](../README.md#documentation)

## Source layout

| Path | Purpose |
| --- | --- |
| `Sources/AgentCore` | Messages, JSON, tool protocol, provider protocol, the loop, sessions, compaction, pricing |
| `Sources/AgentCore/OpenAIProvider.swift` | SSE decoding, cache and usage fields, typed HTTP failures |
| `Sources/AgentCore/AgentThread.swift` | One conversation with its model, history, stop flag and session file |
| `Sources/AgentCore/RPCWire.swift` | Kestrel's RPC commands, responses, and events |
| `Sources/AgentCore/SessionStore.swift` | Native session persistence, crash recovery, and forks |
| `Sources/AgentCore/ModelCatalog.swift` | Context windows and thinking levels for the models we serve |
| `Sources/AgentCore/MCPClient.swift` | A stdio JSON-RPC client for Model Context Protocol servers |
| `Sources/AgentTools` | `read`, `write`, `edit`, `search` (with match counts), `shell`, plus opt-in `subagent`, `skill` and MCP tools |
| `Sources/harness` | The `kestrel` CLI and opt-in terminal chat |
| `Sources/KestrelRPC` | The RPC server as a library: commands, events, host tools, the host transcript |
| `Sources/harness-rpc` | That server as an executable |

## Agent loop

The loop never throws. Its last event is always `.finished(RunResult)` with the
messages produced so far and an optional typed failure, so a caller can append
`newMessages` to its history whether the run worked or not. Every tool call gets
a paired `role: "tool"` result, including unknown tools, bad arguments and calls
cut off by the token limit.

## Retries

Independent tool calls in one turn run concurrently, and the
results go back in the model's call order. Transport failures, 5xx and 429 can
retry with backoff before any output is published; authentication failures are
not retried. For 429 responses, `Retry-After` can be a delay in seconds or a
GMT HTTP date. Time spent reading the error body counts toward that delay.
A stop during backoff ends the wait without sending another request. After
receiving HTTP error headers, Kestrel reads at most 4 KiB of diagnostics and
waits at most one second for the body.

## Core checks

`scripts/check.sh` builds Kestrel, runs the Swift tests, and checks RPC recovery
and provider routing offline. If `DEEPSEEK_API_KEY` is set,
it also runs live RPC conformance and lifecycle checks. Any failed check
makes it exit nonzero.

```sh
scripts/check.sh
scripts/check.sh --ios                  # also build both libraries for iOS
python3 scripts/rpc-robustness.py       # only the offline RPC checks
python3 scripts/rpc-handoff.py          # seeding, holds and continuing, against a scripted provider
```

## Property checks

`SessionInvariantTests`, `ThreadResumeInvariantTests` and
`SteeringInvariantTests` generate model turns, compactions, aborts, and mid-run steers, then check that
sessions replay exactly, results stay paired with calls, and every accepted
steer or follow-up appears exactly once and in order. `SessionStoreTests`
covers session recovery, writer locking, and forks. They are seeded and deterministic;
`HARNESS_INVARIANT_SEEDS=400 swift test --filter Invariant` runs a wider sweep
than the default 40.
