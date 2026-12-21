# RPC and Swift integration

[Kestrel](../README.md#documentation)

`harness-rpc` reads one JSON command per line on stdin and writes responses
and events to stdout. Hosts can read conversation state over RPC. Apps that
read session files directly need to support Kestrel's `.harness-session` format.

## Start the server

Build the server with `swift build --product harness-rpc` and [configure a provider](providers.md).

```sh
.build/debug/harness-rpc --model deepseek-flash --session-dir /tmp/sessions
```

Send each command on its own line through standard input.

```jsonl
{"id":"1","type":"prompt","message":"Create hello.txt"}
{"id":"2","type":"get_messages"}
{"id":"3","type":"abort"}
```

## Flags and commands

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

## Host controls

A host owns its UI, permissions, and tool implementations. For example, an interactive question is an ordinary host tool: the host displays it and sends the answer as a tool result. Kestrel does not know the dialog format.

By default host tools cannot be called from scripts. To expose one, register it with `"codemode":true` and a JavaScript identifier as its name. The script can then call `await tools.lookup({key:42})`. This uses the same host request, never a native JavaScript callback. Only opt in tools safe to automate. Shell and built-in names are reserved.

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

## Copying and recovering sessions

`--copy-session <file> --to <dir> [--id <id>] [--cwd <folder>] [--move]` copies a saved conversation, with its transcript, under a new id or for a folder that moved, with no server running.

A host can go on with a turn that was cut short, with no message invented:

- `get_state` says what a person's Continue would take as `checkpointRecovery`: `{"version":1,"checkpoint":{"token","failedEntryID"}}` when the newest reply failed or was stopped and the conversation ends with input the model hasn't answered, else `{"version":1,"refusal"}` (`recovery_busy`, `recovery_not_failed`, `recovery_consumed`, `recovery_uncertain_tool` for a tool call with no recorded result). `recover_checkpoint` with that `token` and an `operationID` runs it.
- `get_restart_recovery` answers a `checkpoint` (`token`, `fence`, `leafID`) when the conversation ends with input the model hasn't answered (a message, or the results of every call of its last turn): a turn the process ending cut short, or one another harness handed over. Otherwise it answers a `refusal`: `recovery_completed` when the last reply finished, `recovery_uncertain_tool`, `recovery_busy`, or `recovery_unknown` while an accepted continuation never settled. `resume_session` with that `token` and an `operationID` continues it.
- Each continuation's receipt (`operationID`, `token`, `sessionID`, `kind`, `state`: `accepted`, `settled` or `refused`) is synced to `<session-id>.harness-recovery` before any model call and again when the run settles, so the same operation asked again answers with it and runs nothing (another token under it is `recovery_operation_conflict`). `get_recovery_operation` reads it back: `receipt` is null for one never taken, and `accepted` after a crash means the outcome is unknown. `get_capabilities` says `checkpointRecovery` and `restartRecovery`.

## Handing off a conversation

A host can move a conversation between Kestrel and another harness, mid-run included:

- `hold_at_boundary` with `enabled: true` holds the run before its next model request, at a boundary any harness can continue from (the conversation ends with the user's message or with tool results, none of them failed), and writes `{"type":"boundary_held","sessionId"}` once every message before it is out. `enabled: false` lets it go on; `abort` ends it there.
- `--seed-history <file>` takes another harness's conversation into the session before serving it: a JSON object with `messages`, the conversation in the shape `get_messages` answers (`user`, `assistant`, `toolResult`, `custom`, `branchSummary`, `compactionSummary`, `bashExecution`, each with its millisecond `timestamp`), and optionally `context`, what that harness last gave its model. Only messages newer than the session's newest are added, so a seed given twice changes nothing and a conversation coming back adds only what was said elsewhere. Reasoning another provider sealed for itself (signatures, encrypted or redacted reasoning) is dropped; tool call ids a provider can't take are renamed alike in the call and its result.
- The other harness continues the held conversation without a new message through `get_restart_recovery` and `resume_session`, as above.

A host can run a Kestrel thread as a helper another agent started (`--child`). It gets `shepherd_parent_message`, to report to or ask its parent, and `wait`, which waits on a file, a process or a pattern and returns early when the parent writes; a shell command that sleeps a minute or more is refused. `--tools a,b,c` limits the built-in tools to the profile's, and the tools it has are reported once at start as `{"type":"extension_ui_request","method":"notify","message":"{\"shepherdChildTools\":[…]}"}`. The prompts `/shepherd-child-pause` and `/shepherd-child-continue` hold the run before its next model request and let it go. `--seed-messages <file>` starts a new session from the parent's messages (one JSON message per line, read as `--seed-history` reads them), cut before the first tool call that has no result. `get_capabilities` says `child`.

## Host tools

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

## Reasoning and authentication

`set_thinking_level` reaches the provider: `off` sends `{"thinking":{"type":"disabled"}}`,
a published level sends `{"thinking":{"type":"enabled"},"reasoning_effort":<level>}`,
and an unpublished level only turns thinking on, so DeepSeek never sees an
effort it does not accept. The server starts without an API key: metadata
commands work, and a prompt fails as an authentication error the client can
show.

## Steering and events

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

## Sessions and transcripts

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

## Embedding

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

### Provider accounts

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

## Cancellation and stream completion

Abort reaches a running command through a shared stop flag and leaves every tool
call with a result. If an OpenAI-compatible stream ends before a recognized
finish or reports an unrecognized finish reason, Kestrel does not save the
partial response or run its unfinished tool calls. If progress was shown,
it reports the error instead of mixing in a retry. All models use the same
completion policy: read through `[DONE]` or end of body so later usage isn't
lost. A connection loss after a recognized finish keeps the completed turn
without counting interim usage as final.
