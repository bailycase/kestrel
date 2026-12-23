# Providers and authentication

[Kestrel](../README.md#documentation)

Use `--provider` to select a provider and `--model` to choose a model. Run the examples from the repository root after the [release build](../README.md#quick-start). If the binary is outside your `PATH`, use `.build/release/kestrel` in place of `kestrel`.

| Provider | Authentication |
| --- | --- |
| `deepseek` (default) | `DEEPSEEK_API_KEY` |
| `openai` | [ChatGPT plan login](#use-your-chatgpt-plan) |
| `openai-api` | `OPENAI_API_KEY` for API billing |
| `anthropic` | [Anthropic API key](#use-anthropic-models) |
| `gemini` | [Google Cloud login](#use-gemini-through-vertex-ai) |
| `kimi` | `KIMI_API_KEY` at `api.moonshot.ai/v1` |
| `opencode-go` | `OPENCODE_API_KEY` or a saved OpenCode Go key |
| Custom | [Chat Completions endpoint](#custom-endpoints) |

## Manage standalone credentials

Use `kestrel auth status`, `kestrel login opencode-go`, and `kestrel logout opencode-go`.
API key login reads from a terminal without echo, validates before saving in the macOS Keychain,
and works with the other built-in API key providers too. Explicit environment keys take precedence.
Go uses the chat catalog (`kestrel models opencode-go`) and sends a stable session ID on each chat request.
An app embedding Kestrel has its own sign-ins. If it previously used your CLI login,
sign in again in the app; the original CLI credentials remain in place.

## Use your ChatGPT plan

```sh
swift build -c release --product kestrel
.build/release/kestrel login openai
.build/release/kestrel models openai
.build/release/kestrel --provider openai --model gpt-6.3-astra --speed fast --tui
```

Complete the browser sign-in and allow plan usage. Use the model ID in the
first column of the list. `--tui`, `--continue`, and
`harness-rpc --provider openai --model MODEL_FROM_LIST` use the same connection. `--speed fast` requests faster generation and may consume more plan credits. Omit it or use `--speed standard` for normal service. Speed is independent of `--thinking`. `--provider openai-api` takes `--speed` too, at OpenAI's own endpoint only. Over RPC, `set_service_tier` with `{"tier":"fast"}` or `"standard"` changes it from the next model call; `get_state` reports `serviceTier`, and the model's `serviceTiers` lists what it takes.
Use the same model when resuming a ChatGPT conversation.

Kestrel uses [OpenAI's official open-source sign-in flow](https://developers.openai.com/siwc/token-sharing-open-source)
and sends requests directly to the Responses API with server-side response
storage disabled. Kestrel reuses a WebSocket for the thread and can fall back to HTTP before sending a turn. Kestrel still runs shell and Codemode locally and keeps its
own sessions. Account tokens live in an owner-only file outside the repo, are
renewed automatically, and aren't passed to tools or written to session logs.
This version keeps one local ChatGPT account registration. Run
`kestrel logout openai` to revoke the session and clear tokens locally.

Eligible ChatGPT accounts use their plan limits. This mode does not fall back
to API-key billing, and rejects explicit `--base-url` or `--api-key` overrides.

## Use Anthropic models

Set `ANTHROPIC_API_KEY` (or pass `--api-key`) for API billing through
Anthropic's OpenAI compatibility endpoint:

```sh
export ANTHROPIC_API_KEY=...
.build/release/kestrel --provider anthropic --model MODEL --tui
```

## Use Gemini through Vertex AI

Install the Google Cloud CLI and run `kestrel login gemini`. Set `GOOGLE_CLOUD_PROJECT` to a project with Vertex AI enabled and appropriate access. Use `--provider gemini --model google/MODEL_ID`. Google Cloud bills this usage separately from Gemini subscriptions.

Run `kestrel logout gemini` to revoke accounts in Kestrel's separate Cloud CLI configuration. Restart existing threads after changing accounts.

## Custom endpoints

For another Chat Completions service use `--provider partner --base-url https://example.org/v1 --model MODEL` and pass `HARNESS_API_KEY` in that process only. HTTP is allowed only on loopback. Never put credentials in URLs. A generic harness key overrides provider keys on compatible endpoints.

## Provider discovery

Run `kestrel providers --json` before creating a thread. The versioned `providers` array reports local configuration only, not live access or quota. `state` is `configured`, `not_configured`, or `unavailable`. For Gemini also check `projectConfigured`. Launch the indicated `login` arguments with `kestrel` in a visible terminal on user request, then refresh discovery. Do not send credentials through the transcript or RPC.

For live discovery, run `kestrel models ID --json` with `openai` (ChatGPT), `anthropic`, `openai-api`, `deepseek`, `kimi`, or a custom endpoint ID. For a custom catalog, set `HARNESS_BASE_URL` and `HARNESS_API_KEY` in that process. This command returns `{"version":1,"provider":"partner","models":[{"id":"org/model"}]}`. Compatible endpoints must support `GET /models` relative to their configured API root. If discovery is unavailable, allow manual model entry. Anthropic JSON discovery follows inference: it needs a nonempty `ANTHROPIC_API_KEY`. Supply a project-enabled Gemini model ID directly.

## Connecting a host

Start `harness-rpc --provider ID --model MODEL` per thread. Model IDs are opaque; pass the provider separately. Use `--no-tools` for metadata-only clients or `--no-builtin-tools` for a host-supplied tool set. `--read-only` keeps only reading and searching files: no shell, edits, subagents, MCP servers or host tools, as for a side question about a conversation.

Kestrel owns the agent loop for every provider.

Use `harness-rpc --provider ID --model MODEL` for a native thread. Launch one process per provider. Send `get_capabilities`, `get_state`, and `get_available_models` over stdin. To change accounts or endpoints, restart the process instead of passing another provider to `set_model`. Supply host instructions with `--system-prompt-file PATH` (UTF-8). A custom prompt replaces the built-in instructions; skill descriptions still append. The account catalog is live for ChatGPT. For an endpoint, launch with the desired model ID; Kestrel advertises the configured model, not a remote inventory.

## Prompt caching

Kestrel asks providers to cache each thread's prompt, as pi does. ChatGPT requests carry a `prompt_cache_key` and `session-id` header from the thread's session ID. Requests to OpenAI's API at `api.openai.com` carry the same key. Other compatible endpoints get neither: some reject unknown fields, and most cache by prefix on their own. Claude requests through the credential helper mark the system blocks, the last tool and the newest user message with `cache_control`. That is at most four breakpoints, and the message mark moves forward each turn. Request bodies use sorted keys, so earlier turns stay byte-identical, also after a restart. `KESTREL_CACHE_RETENTION=long` asks Claude for a one-hour cache and OpenAI's API for 24 hours; the ChatGPT route keeps its default. `none` turns the hints off. A forked or copied session has a new ID, so it starts a new OpenAI key. Claude API-key threads go through Anthropic's OpenAI-compatible endpoint and get no breakpoints.
