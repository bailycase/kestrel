<p align="center">
  <img src="branding/kestrel.png" width="144" alt="Kestrel logo">
</p>

<h1 align="center">Kestrel</h1>

<p align="center"><em>Small wings. Sharp eyes.</em></p>

Kestrel is a lightweight coding agent written in Swift for the macOS terminal. It reads and edits files, runs commands, and streams responses using an eligible [ChatGPT plan](#use-your-chatgpt-plan) or an [OpenAI-compatible provider](#provider-setup).

## Quick start

```sh
swift build -c release --product kestrel
export DEEPSEEK_API_KEY=...
.build/release/kestrel "Create hello.txt with one line: Hello, Kestrel!"
```

Answer text goes to stdout, tool activity and usage go to stderr:

```
→ write {"path": "hello.txt", "content": "Hello, Kestrel!\n"}
← write ok · wrote hello.txt (16 bytes)
Wrote hello.txt.
· 2 turns, 1 tool calls, 1840 in (1536 cached) / 24 out, $0.00004, 2.1s
```

The one-shot usage line includes reported tokens from automatic summaries, even
when a summary is discarded. If any request may be missing usage, it labels the
counts incomplete and omits the estimated price.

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

### Provider discovery

Run `kestrel providers --json` before creating a thread. The versioned `providers` array reports local configuration only, not live access or quota. `state` is `configured`, `not_configured`, or `unavailable`. For Gemini also check `projectConfigured`. Launch the indicated `login` arguments with `kestrel` in a visible terminal on user request, then refresh discovery. Do not send credentials through the transcript or RPC.

For live discovery, run `kestrel models ID --json` with `openai` (ChatGPT), `anthropic`, `openai-api`, `deepseek`, `kimi`, or a custom endpoint ID. For a custom catalog, set `HARNESS_BASE_URL` and `HARNESS_API_KEY` in that process. This command returns `{"version":1,"provider":"partner","models":[{"id":"org/model"}]}`. Compatible endpoints must support `GET /models` relative to their configured API root. If discovery is unavailable, allow manual model entry. Anthropic JSON discovery follows inference: it needs a nonempty `ANTHROPIC_API_KEY`. Supply a project-enabled Gemini model ID directly.

Start `harness-rpc --provider ID --model MODEL` per thread. Model IDs are opaque; pass the provider separately. Use `--no-tools` for metadata-only clients or `--no-builtin-tools` for a host-supplied tool set. `--read-only` keeps only reading and searching files: no shell, edits, subagents, MCP servers or host tools, as for a side question about a conversation.

Kestrel uses [OpenAI's official open-source sign-in flow](https://developers.openai.com/siwc/token-sharing-open-source)
and sends requests directly to the Responses API with server-side response
storage disabled. ChatGPT threads reuse a secure WebSocket. If the upgrade fails
before sending the request, Kestrel uses HTTP streaming instead. If a connection
drops after sending starts, Kestrel reports the interruption rather than silently
submitting the same turn twice. Each request still includes its full history.
Kestrel still runs shell and Codemode locally and keeps its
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

## Provider setup

Use `harness-rpc --provider ID --model MODEL` for a native thread. Launch one process per provider. Send `get_capabilities`, `get_state`, and `get_available_models` over stdin. To change accounts or endpoints, restart the process instead of passing another provider to `set_model`. Supply host instructions with `--system-prompt-file PATH` (UTF-8). A custom prompt replaces the built-in instructions; skill descriptions still append. The account catalog is live for ChatGPT. For an endpoint, launch with the desired model ID; Kestrel advertises the configured model, not a remote inventory.

- `openai`: ChatGPT plan login above. `openai-api` instead uses `OPENAI_API_KEY` and API billing.
- `anthropic`: set `ANTHROPIC_API_KEY` for API billing.
- Kestrel owns the agent loop for every provider.
- `gemini`: install Google Cloud CLI, run `kestrel login gemini`, and set `GOOGLE_CLOUD_PROJECT` to a project with Vertex AI enabled and appropriate access. Use `--model google/MODEL_ID`. Google Cloud billing applies, not a Gemini subscription. `kestrel logout gemini` revokes accounts in Kestrel's separate Cloud CLI configuration. Restart existing threads after account changes.
- `deepseek` uses `DEEPSEEK_API_KEY`; `kimi` uses `KIMI_API_KEY` at `api.moonshot.ai/v1`.
- For another Chat Completions service use `--provider partner --base-url https://example.org/v1 --model MODEL` and pass `HARNESS_API_KEY` in that process only. HTTP is allowed only on loopback. Never put credentials in URLs. A generic harness key overrides provider keys on compatible endpoints.

### Prompt caching

Kestrel asks providers to cache each thread's prompt, as pi does. ChatGPT requests carry a `prompt_cache_key` and `session-id` header from the thread's session ID. Requests to OpenAI's API at `api.openai.com` carry the same key. Other compatible endpoints get neither: some reject unknown fields, and most cache by prefix on their own. Claude requests through the credential helper mark the system blocks, the last tool and the newest user message with `cache_control`. That is at most four breakpoints, and the message mark moves forward each turn. Request bodies use sorted keys, so earlier turns stay byte-identical, also after a restart. `KESTREL_CACHE_RETENTION=long` asks Claude for a one-hour cache and OpenAI's API for 24 hours; the ChatGPT route keeps its default. `none` turns the hints off. A forked or copied session has a new ID, so it starts a new OpenAI key. Claude API-key threads go through Anthropic's OpenAI-compatible endpoint and get no breakpoints.

## Interactive chat

Run `.build/release/kestrel --tui` on macOS for a lightweight chat in your
terminal's scrollback. Use the same provider URL, key, and model as in
one-shot mode. The chat streams answers and shows short tool results.

- **Enter** sends a prompt. There is one reply at a time.
- **Ctrl-C** stops a reply or exits if no reply is running.
- **Ctrl-D** or **`/quit`** exits. **`/help`** lists the controls.
- **`--tui --continue`** resumes the latest saved conversation in this
  directory. **`--tui --no-session`** keeps the conversation in memory.

It needs an interactive terminal and adds no dependencies. One-shot
commands and piped prompts still use the existing CLI.

## What is here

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

The loop never throws. Its last event is always `.finished(RunResult)` with the
messages produced so far and an optional typed failure, so a caller can append
`newMessages` to its history whether the run worked or not. Every tool call gets
a paired `role: "tool"` result, including unknown tools, bad arguments and calls
cut off by the token limit.

Independent tool calls in one turn run concurrently, and the
results go back in the model's call order. Transport failures, 5xx and 429 can
retry with backoff before any output is published; authentication failures are
not retried. For 429 responses, `Retry-After` can be a delay in seconds or a
GMT HTTP date. Time spent reading the error body counts toward that delay.
A stop during backoff ends the wait without sending another request. After
receiving HTTP error headers, Kestrel reads at most 4 KiB of diagnostics and
waits at most one second for the body.
`search` runs ripgrep so locating a line costs a few hundred bytes instead of a
whole file. If the matches fit in the preview on their own, the tool can drop
implicit surrounding context rather than hide matches. Set `context` explicitly
to include surrounding lines within the preview limit. `edit` takes `replace_all`
so a rename is one call. An edit that validates but leaves the same file bytes
reports `unchanged` and does not rewrite the file.

MCP servers are tools too: `--mcp "<command>"` (repeatable) spawns a server,
initializes it, and exposes each of its tools under its own name, with the
server's schema. A tool whose name already exists locally is skipped and named
on stderr, so a server cannot quietly shadow a built-in. `close` takes the child process group down on a clean exit; a
killed host can leave a server running. A JSON object names a server, so its tools are called `mcp__<name>__<tool>`: `{"name","command":[…],"env":{…}}` starts one, and `{"name","url","headers":{…}}` reaches one over HTTP (the Streamable HTTP transport), sending those headers on every request. A named server's `url`, and its `env` and `headers` values, may hold `${NAME}` or `${NAME:-fallback}`, expanded from Kestrel's own environment at launch, so a secret can travel in the environment instead of on the command line; a variable that is not set stops that server alone, and stderr names the variable, never a value. A named HTTP server with `"auth":"host"` is one the host signs in to (OAuth): Kestrel holds no refresh token and asks the host for each request's `Authorization` (`mcp_credential_request`, below), connecting it once the host can answer; a run's first request waits for it (up to 10 seconds). `"tools":[…]` offers only those of the server's tools, `"exclude":[…]` every tool but those, `"readOnly":{"writes":[…],"reason":"…"}` keeps its write tools from running (each is still offered, and a call is answered with `reason`, its `{tool}` the tool's name, without reaching the server; a write is a tool whose name, with every character but letters, digits and `_` read as `_`, matches a `writes` pattern, `*` matching anything, or with none given any tool the server doesn't mark `readOnlyHint`), `"timeout"` (seconds) replaces `--mcp-timeout` for that server, and `"cwd"` (relative to `--cwd`) is the folder a stdio server starts in. A command given as a JSON array (`--mcp '["/path with spaces/server","--flag"]'`) is used word for word, and `--mcp-timeout <seconds>` (default 30) is how long one call may take, for a server whose tools wait on a person.

`skill` loads a procedure from `<directory>/<name>/SKILL.md` on demand: the
prompt carries only each skill's name and description, and the tool returns the
body. Pass `--skills <dir>` to either binary to enable it.

`subagent` runs a nested loop with its own history and the same tools, streams
its text as tool output, and returns only its final answer, so the parent's
context stays small. It is off by default: `harness-rpc --subagents` adds it,
built from the parent's tool list so a child cannot spawn another child.

## Options

```
--provider NAME      openai, anthropic, gemini, deepseek, kimi, openai-api or custom endpoint ID
--model <id>          default $HARNESS_MODEL or deepseek-flash for API-key mode
--base-url <url>      default $HARNESS_BASE_URL or https://api.deepseek.com
--api-key <key>       explicit key; prefer the matching provider environment variable
--max-turns <n>       model requests per prompt, default 25
--context-window <n>  model context window, for compaction, default 1000000
--continue            resume the last session recorded for this directory
--tui                 open the interactive terminal chat (macOS)
--no-session          do not persist the session or its tool output
--skills <dir>        load <dir>/<name>/SKILL.md as skills
```

The CLI saves native `<id>.harness-session` files under
`~/Library/Application Support/harness/sessions`. `--continue` opens the most
recently updated native session for the current working directory. A renamed
journal whose filename doesn't match its saved session ID is skipped. Existing
pi-format files are left untouched and are not imported.

Sessions append records as the conversation runs. Reopening after a process
crash ignores an incomplete final record and puts completed parallel tool
results back in call order. An unfinished call gets an interruption error and
is never rerun automatically. Only one process can write a session at a time.

Independent tool calls run concurrently within a batch, with no opt-out. Direct reads,
writes, and edits to the same file run in the order requested. Searches also
keep their order relative to mutations in the same batch, while read-only
search batches still run in parallel. Shell commands wait for earlier calls
in the batch and finish before later ones start, so
a test command can see the edit before it. Later calls resolve paths after the
command exits, including symlinks it just created. Shell commands get EOF on
standard input unless they supply their own input, for example with a pipe
or here-document. They do not read from the RPC or CLI input stream.
On abort or timeout, the command group gets 200 ms to handle `SIGTERM`
before Kestrel force-stops it.

`--thinking low|high|max|off` sets reasoning effort; omit it for the provider's
default.

Neither executable asks for tool approvals or confines files to the working
directory. Tools run as the current OS user, without elevating privileges.
Use only prompts and tools you trust. Both executables reject the old
`--approve` flag instead of silently ignoring it.

### Codemode

On macOS, `kestrel` (including `--tui`) and `harness-rpc` always expose two
built-in tools: `shell` for commands and `codemode` for file work. They still
accept explicitly configured tools, such as RPC host tools. Codemode starts
a JavaScriptCore worker only when the model calls it. Neither executable
accepts the old `--no-codemode` flag.

A conversation that moved here from pi carries pi's tool calls, and the model
copies their names. Kestrel accepts them without offering them (`Tool.alias`):
`bash` runs as `shell`, `read`, `edit`, `write` and `grep` as the file tools
Codemode wraps (pi's `oldText`/`newText` and `ignoreCase`/`literal` translated),
and `find` and `ls` as shell commands. A tool with the name always wins.

On the ChatGPT plan route, Codemode takes JavaScript directly through a
Responses custom text tool. Shell and host tools still take JSON. Older sessions
with JSON Codemode calls can be resumed alongside native script calls. The
Chat Completions route continues to use JSON for all tools.

The tool takes a `script` string containing an async JavaScript function body.
For example, a script can read two files in parallel and return only their sizes:

```js
const files = await Promise.all([
  tools.read({ path: "README.md" }),
  tools.read({ path: "Package.swift" }),
]);
return files.map(file => file.length);
```

`tools.read({path: "src/main.py", from: "def run("})` starts at the first line
containing that exact, case-sensitive text and returns up to 80 lines with line
numbers in the footer. Use `limit` to change the page size or `offset` instead
of `from` to start at a known line. After a successful write or changed edit,
the completion header notes when the workspace and its parents have no `.git`
entry. The script's returned text is unchanged.

Scripts call `tools.read`, `tools.search`, `tools.edit`, `tools.write`, and
`tools.read_output`. `await` sequences dependent calls. Adjacent independent
reads can overlap, but edits, writes and commands run alone in call order. Tool failures reject the promise; use
`Promise.allSettled` to keep successful results. `text()`, `console.log()` and
`return` are the only output sent back to the model. Scripts have a 30-second
default timeout, configurable with `timeout_ms`, and a 128-call limit.
The parent checks the worker's resident memory and stops it if it observes
more than 256 MiB. RPC `abort` stops the worker without waiting for the
script deadline.

The worker has no native shell, network, or direct filesystem APIs. In writable RPC
sessions a host can opt in to `await tools.shell({command, timeout})` by sending
`set_tool_gate` with `enabled`, `results` and `scriptShell` all true and no `tools`
filter. The parent runs the same visible shell tool under its normal gate and result
review. Unavailable in read-only sessions. Its file tools
have the same access as direct calls. A failed or cancelled script does not
undo changes that already completed. MCP tools, image and model calls, and
a persistent script store aren't available inside scripts.

When a request exceeds the context window and a turn remains, the run tries
one tool-free summary of the older conversation. It retries only if the
summary reduces the estimated context size. Otherwise it keeps the old
history and reports the original context error. Other
request errors, such as an unsupported field or an oversized tool description,
do not start compaction. If a stop is already pending, it skips recovery.
The loop also tries to summarize
after a tool batch if the last request's prompt passed the threshold and
another model turn can use the summary. A stop during either kind of automatic
summary keeps the conversation and completed tool results intact.
After three summary attempts in a run, it stops trying proactively, including
when the CLI exits. A later context overflow can still trigger recovery. The
cut never separates a tool call from its result. The tail is capped by tokens
as well as message count. A tool result too large for that budget is truncated
with a note, so the call and its result stay paired.

A tool result over 64 KB is never lost: the full text is written under
`~/Library/Application Support/harness/outputs`, the message keeps the first part
plus a note with the call ID. On macOS, `tools.read_output` inside Codemode
pages the rest by line. With no store configured the note says the output was truncated and
stops there.
`harness-rpc` turns it on at 75% of the model's context window or at
`--compact-after <tokens>`, and reports `compaction_start` and `compaction_end`
on the wire as it happens. The session keeps the original transcript and
records the exact compacted context separately for resume. If the summary
request is interrupted, Kestrel keeps the previous context. When compacting an
already summarized conversation, it sends the previous summary once, in the
conversation data rather than the system instructions. Both automatic and manual
summaries use the session's thinking level, including `off`.

## RPC mode

`harness-rpc` reads one JSON command per line on stdin and writes responses
and events to stdout. Hosts can read conversation state over RPC. Apps that
read session files directly need to support Kestrel's `.harness-session` format.

```sh
.build/debug/harness-rpc --model deepseek-flash --session-dir /tmp/sessions
{"id":"1","type":"prompt","message":"Create hello.txt"}
{"id":"2","type":"get_messages"}
{"id":"3","type":"abort"}
```

Flags: `--session-dir`, `--session-id`, `--cwd`, `--model`, `--thinking`,
`--skills <dir>`, `--prompts <dir>`, `--subagents`, `--mcp "<command>"`, `--system-prompt-file`,
`--append-system-prompt-file`, `--read-only`, `--trim-context`, `--compact-at`, `--context-window`,
`--describe-images`, `--seed-history`, `--child`, `--tools`, `--seed-messages`.

Commands: `prompt`, `abort`, `steer`, `follow_up`, `clear_queue`, `get_state`,
`get_messages`, `get_session_stats`, `get_available_thinking_levels`,
`get_available_models`, `set_model`, `set_thinking_level`, `set_auto_compaction`,
`compact`, `get_commands`, `register_tools`, `tool_response`, `tool_output`,
`get_capabilities`, `fork_session`, `set_instructions`, `set_tool_gate`, `set_settle_gate`, `set_input_gate`,
`custom_message`, `context_message`, `register_commands`, `set_hidden_tools`, `complete`, `set_context_trim`,
`set_compaction`, `set_image_describer`, `hold_at_boundary`, `get_restart_recovery`, `recover_checkpoint`,
`resume_session`, `get_recovery_operation`, `mcp_credential_response`.

Use `--session-dir DIR --session-id ID` to persist or reopen a native journal.
Send `{"type":"fork_session","sessionId":"new-id"}` while idle to copy committed history,
optionally passing `throughRecord` (native journal record count, not message index).
Open the new ID in a separate process. The original thread stays on its branch.
`get_available_models` returns the OpenAI account catalog, DeepSeek catalog or
configured endpoint model. Use `--system-prompt-file PATH` to replace the built-in prompt.
`compact` is refused with `busy` while a run is in flight, so it cannot clobber
messages that run is still writing. Unknown commands
get a failed response instead of a crash.

A host owns its UI, permissions, and tool implementations. For example, an interactive question is an ordinary host tool: the host displays it and sends the answer as a tool result. Kestrel does not know the dialog format.

By default host tools cannot be called from scripts. To expose one, register it with `"codemode":true` and a JavaScript identifier as its name. The script can then call `await tools.lookup({key:42})`. This uses the same host request, never a native JavaScript callback. Only opt in tools safe to automate. Add `"parallelRead":true` only to independent, side-effect-free host queries that can run concurrently. Shell and built-in names are reserved.

A host can also shape a run without owning the loop:

- `set_instructions` with `text` adds the host's instructions to the system prompt of the runs that start after it. With a `section` name it replaces only that section, so separate parts of a host (a Project's live context, a goal) never overwrite each other; sections join in the order of their names, the unnamed one first, so the same sections always make the same prompt.
- `custom_message` adds a host message to the conversation, as a pi extension's `sendMessage` does: `customType`, `content`, `display` (default true), `details`, and `context: false` for one the model doesn't read (shown only). On an idle thread it joins now (`{"disposition":"appended"}`), or with `triggerTurn` starts a run (`"started"`). During a run it waits (`"queued"`) as `deliverAs` says: `steer` (the default) joins with the person's steering, after the next tool batch or after the final answer, where the run takes another turn to read it; `context` joins after the next tool batch, or as the run ends, and never asks for another model request; `followUp` joins once the run settles, in a run of its own with `triggerTurn`. It is saved and shown to the host as a `custom` message (`message_start`/`message_end`, and in `get_messages`), hidden unless `display`.
- `context_message` with `content` (and optionally `customType`, `details`, `display`, default false) is `custom_message` with `deliverAs: "context"`, as 0.1.13 named it; it answers `{"delivery":"added"}` or `"queued"`.
- `--prompts <dir>` (repeatable) makes each `*.md` file a slash command: `/name args` is replaced by the file's body, with `$1`…`$9`, `$@` and `$ARGUMENTS` filled in. `--skills <dir>` is repeatable too, and `/skill:<name>` loads a skill. `get_commands` lists both.
- `set_tool_gate` with `enabled` (and optionally `tools`, a list of names) makes the engine ask before a tool call runs. It writes `{"type":"tool_gate_request","id","toolCallId","toolName","arguments"}` and waits for `{"type":"tool_gate_response","id","action":"allow"|"deny","reason","arguments"}`. `allow` may carry replacement arguments; `deny` gives the model the reason as the call's result. No answer within the host tool timeout denies the call.
  With `"results":true` it also writes `tool_result_request` after each gated call (Codemode's own calls included) and the host's `tool_result_response` may change what the model reads of the result.
- A server with `"auth":"host"` asks `{"type":"mcp_credential_request","id","server","reason","rejected"?,"challenge"?}` and waits for `{"type":"mcp_credential_response","id","authorization"?,"credential"?,"expiresAt"?,"error"?,"message"?}`. `reason` is `start` (its first request), `expiring` (the value given expires within 30 seconds of `expiresAt`, in milliseconds), `unauthorized` (the server refused it, 401 or a 403 asking for more scope: `rejected` is the `credential` the host named it by, `challenge` the server's `WWW-Authenticate`) or `check` (it needed a sign-in: was one made since? asked before each call, and before a run for a server not yet connected). An `authorization` is sent until the server refuses it or it nears `expiresAt`, a refused request goes again once with the next answer, and an answer with neither it nor `error` sends none. `"error":"needs_sign_in"` gives the model `message` as the tool's result (and, at startup, a `notify` names the server); `"error":"failed"` fails the request. No answer within the host tool timeout fails it.
- `set_settle_gate` asks the host (`settle_gate_request`) before a run settles; a `settle_gate_response` with `messages` carries the run on with them. `set_input_gate` asks (`input_gate_request`) before a prompt is taken; the answer may take it itself (`"action":"handled"`), replace its text, or add messages before it. No answer within the host tool timeout leaves Kestrel doing what it would alone.
- `register_commands` lists the host's own slash commands in `get_commands`; a prompt starting with one reaches the host instead of the model. `set_hidden_tools` keeps named tools out of the next run's requests.
- `complete` asks the thread's model for one reply outside the conversation (`prompt`, `systemPrompt`, optional `model` and `tools`), for a title or summary.
- `set_context_trim` (or `--trim-context`) keeps old tool output out of what the model is sent: huge results are clipped, and once the context passes a share of the window the oldest results and long tool arguments are cleared in one batch, remembered beside the session. `set_compaction` with `percent` (or `--compact-at`, with `--context-window`) sets when a run compacts.
- `set_image_describer` with `candidates` (`{provider, model}`), or `--describe-images <provider>:<model>`, sends a model that can't view images another model's description of each one; the conversation keeps the image.
- `--read-only` (a host's side question) offers only `read`, `search` and `read_output`, with a prompt that says so: no shell, edits, MCP servers, subagents or host tools.

`get_capabilities` reports each of these.

A tool can return pictures beside its text (an MCP `image` block, such as a screenshot). They are saved with the result, shown to the host as `image` content, and sent to the model: inside the result where the API takes that, and as a user message after the tool results where it does not.

`--copy-session <file> --to <dir> [--id <id>] [--cwd <folder>] [--move]` copies a saved conversation, with its transcript, under a new id or for a folder that moved, with no server running.

A host can go on with a turn that was cut short, with no message invented:

- `get_state` says what a person's Continue would take as `checkpointRecovery`: `{"version":1,"checkpoint":{"token","failedEntryID"}}` when the newest reply failed or was stopped and the conversation ends with input the model hasn't answered, else `{"version":1,"refusal"}` (`recovery_busy`, `recovery_not_failed`, `recovery_consumed`, `recovery_uncertain_tool` for a tool call with no recorded result). `recover_checkpoint` with that `token` and an `operationID` runs it.
- `get_restart_recovery` answers a `checkpoint` (`token`, `fence`, `leafID`) when the conversation ends with input the model hasn't answered (a message, or the results of every call of its last turn): a turn the process ending cut short, or one another harness handed over. Otherwise it answers a `refusal`: `recovery_completed` when the last reply finished, `recovery_uncertain_tool`, `recovery_busy`, or `recovery_unknown` while an accepted continuation never settled. `resume_session` with that `token` and an `operationID` continues it.
- Each continuation's receipt (`operationID`, `token`, `sessionID`, `kind`, `state`: `accepted`, `settled` or `refused`) is synced to `<session-id>.harness-recovery` before any model call and again when the run settles, so the same operation asked again answers with it and runs nothing (another token under it is `recovery_operation_conflict`). `get_recovery_operation` reads it back: `receipt` is null for one never taken, and `accepted` after a crash means the outcome is unknown. `get_capabilities` says `checkpointRecovery` and `restartRecovery`.

A host can move a conversation between Kestrel and another harness, mid-run included:

- `hold_at_boundary` with `enabled: true` holds the run before its next model request, at a boundary any harness can continue from (the conversation ends with the user's message or with tool results, none of them failed), and writes `{"type":"boundary_held","sessionId"}` once every message before it is out. `enabled: false` lets it go on; `abort` ends it there.
- `--seed-history <file>` takes another harness's conversation into the session before serving it: a JSON object with `messages`, the conversation in the shape `get_messages` answers (`user`, `assistant`, `toolResult`, `custom`, `branchSummary`, `compactionSummary`, `bashExecution`, each with its millisecond `timestamp`), and optionally `context`, what that harness last gave its model. Only messages newer than the session's newest are added, so a seed given twice changes nothing and a conversation coming back adds only what was said elsewhere. Reasoning another provider sealed for itself (signatures, encrypted or redacted reasoning) is dropped; tool call ids a provider can't take are renamed alike in the call and its result.
- The other harness continues the held conversation without a new message through `get_restart_recovery` and `resume_session`, as above.

A host can run a Kestrel thread as a helper another agent started (`--child`). It gets `shepherd_parent_message`, to report to or ask its parent, and `wait`, which waits on a file, a process or a pattern and returns early when the parent writes; a shell command that sleeps a minute or more is refused. `--tools a,b,c` limits the built-in tools to the profile's, and the tools it has are reported once at start as `{"type":"extension_ui_request","method":"notify","message":"{\"shepherdChildTools\":[…]}"}`. The prompts `/shepherd-child-pause` and `/shepherd-child-continue` hold the run before its next model request and let it go. `--seed-messages <file>` starts a new session from the parent's messages (one JSON message per line, read as `--seed-history` reads them), cut before the first tool call that has no result. `get_capabilities` says `child`.

A host can serve its own tools. `register_tools` takes definitions of
`{"name", "description", "parameters"}`. When the model calls one, the engine
writes `{"type":"tool_request","id","toolName","arguments","toolCallId"}` (the model's call it answers) and waits for the
host's `{"type":"tool_response","id","content","isError"}` before continuing.
`content` is a string, or MCP-style blocks (`{"type":"text","text"}` and
`{"type":"image","data","mimeType"}`), so a host tool can return a screenshot as an
MCP server does. Tools can be registered before the first prompt. No answer times
out after two minutes (`--host-tool-timeout <seconds>`), and a closed stdin fails
whatever is still waiting. A call that stops waiting without the host's answer
(an `abort`, a cancelled run, a timeout) is announced as
`{"type":"tool_cancel","id","reason"}` (`aborted`, `cancelled` or `timeout`) so the
host can stop the work; a late `tool_response` to it is acknowledged and dropped.
`get_capabilities` says `hostToolBlocks` and `hostToolCancel`. While a tool runs the host may publish
`{"type":"tool_output","id","chunk"}`, which reaches the host as
`tool_execution_update`, the same event a local tool's output uses. `scripts/rpc-host-tools.py` drives that path against a live model, and
`scripts/rpc-lifecycle.py` covers aborting mid-call, dropping the connection while
a call waits, a late answer, tool names that collide, and compaction surviving a
restart. The offline RPC checks also verify that `abort` stops a silent provider
request and that the next prompt can run on the same thread.

`set_thinking_level` reaches the provider: `off` sends `{"thinking":{"type":"disabled"}}`,
a published level sends `{"thinking":{"type":"enabled"},"reasoning_effort":<level>}`,
and an unpublished level only turns thinking on, so DeepSeek never sees an
effort it does not accept. The server starts without an API key: metadata
commands work, and a prompt fails as an authentication error the client can
show.

A `steer` message joins the current run at the next tool boundary. If it
arrives after the last boundary, it can start another run like `follow_up`.
Both report through `queue_update`. `agent_settled` arrives after the queued
runs finish, or when the thread is aborted.

Events: `agent_start`, `agent_end`, `agent_settled`, `turn_start`, `turn_end`
(one per model request), `queue_update`, `compaction_start`, `compaction_end`,
`message_start`, `message_update` (text, thinking and tool-call deltas, done,
error), `message_end`, `tool_execution_start`, `tool_execution_update`,
`tool_execution_end`.

A tool call streams before it runs: `toolcall_start` with its id and name,
`toolcall_delta` for each fragment of the JSON arguments, then `toolcall_end`
with the assembled call. `tool_execution_start` fires when the call is
dispatched, not while it waits for earlier calls. A running tool can publish
`tool_execution_update`. Every call gets a `tool_execution_end` result, even
if it was skipped before dispatch.

RPC writes `<session-id>.harness-session` under `--session-dir`. Start it again
with the same directory, session ID, and working directory to reopen it.
Without `--session-dir`, RPC keeps the conversation in memory.

Beside it, RPC keeps `<session-id>.harness-transcript`: the thread as a host
shows it, one JSON message per line, appended as each message ends. The session
file is the model's context, which a compaction rewrites; the transcript keeps
every message, including the ones a compaction summarized, a stopped reply's
partial text, and a `compactionSummary` row where each compaction happened.
`get_messages` answers from it. Every message has a `timestamp` in milliseconds
that is unique and increasing within the session, so a host can use it as the
message's identity across restarts. Assistant messages also carry `api`,
`provider`, `model` and `usage`. A session saved before transcripts existed gets
one from its messages the first time it is opened.

### Embedding

The `KestrelRPC` library product is the same server:
`await KestrelServer.main(arguments:)` serves one thread on stdin and stdout and
exits when stdin closes. Codemode starts its worker by running the current
executable again with one argument, so an embedding executable must hand that
launch to the server too: check `KestrelServer.isWorkerLaunch(arguments)` before
starting anything else. `--provider-label NAME` makes models, messages and
`set_model` use the host's own name for the provider.

Started with the single argument `--list-models`, the server prints the models
of every provider that is set up on this Mac as one JSON object
(`{"version":1,"models":[{"provider","id","name","reasoning","thinkingLevels","images"}]}`)
and exits, for a host's model picker.

A host that keeps provider keys itself (for example in the Keychain) passes them
in memory: `KestrelServer.main(arguments:apiKeys:)` takes `["kimi": key, ...]`.
A key is used only for `anthropic`, `openai-api`, `kimi` or `deepseek` at that
provider's own endpoint, never with `--base-url`, and a launch's `--api-key`
wins. `--list-models` then also lists those providers' live catalogs (an
unreadable one is left out), and Gemini models when `GOOGLE_CLOUD_PROJECT` is
set and Kestrel's Google account is signed in.

`KestrelAccounts` (macOS) serves a settings screen: `chatGPTEmail()`,
`signInChatGPT(openBrowser:)` (optionally with `callback:` to paste a redirect
from a browser on another machine), `signOutChatGPT()`, the same three for
Google Cloud (`googleCloudEmail`, `signInGoogleCloud`, `signOutGoogleCloud`,
using the installed Cloud CLI without a terminal), and `validateKey(_:provider:)`.
Errors are `KestrelAccountError` or `CancellationError`, and never contain a
credential.

`SessionStore.fork` copies through a chosen record into a new session ID,
preserving the transcript and checkpoints up to that point without changing
the source.

Abort reaches a running command through a shared stop flag and leaves every tool
call with a result. If an OpenAI-compatible stream ends before a recognized
finish or reports an unrecognized finish reason, Kestrel does not save the
partial response or run its unfinished tool calls. If progress was shown,
it reports the error instead of mixing in a retry. All models use the same
completion policy: read through `[DONE]` or end of body so later usage isn't
lost. A connection loss after a recognized finish keeps the completed turn
without counting interim usage as final.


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
