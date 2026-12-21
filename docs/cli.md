# Command line and sessions

[Kestrel](../README.md#documentation)

Build Kestrel from the [quick start](../README.md#quick-start) and [configure a provider](providers.md).

Neither executable asks for tool approvals or confines files to the working
directory. Tools run as the current OS user, without elevating privileges.
Use only prompts and tools you trust. Both executables reject the old
`--approve` flag instead of silently ignoring it.

## Run a single prompt

```sh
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

`--thinking low|high|max|off` sets reasoning effort; omit it for the provider's
default.

## Session storage and recovery

The CLI saves native `<id>.harness-session` files under
`~/Library/Application Support/harness/sessions`. `--continue` opens the most
recently updated native session for the current working directory. A renamed
journal whose filename doesn't match its saved session ID is skipped. Existing
pi-format files are left untouched and are not imported.

Sessions append records as the conversation runs. Reopening after a process
crash ignores an incomplete final record and puts completed parallel tool
results back in call order. An unfinished call gets an interruption error and
is never rerun automatically. Only one process can write a session at a time.

## Context compaction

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

`harness-rpc` enables automatic compaction at 75% of the model's context window or at
`--compact-after <tokens>`, and reports `compaction_start` and `compaction_end`
on the wire as it happens. The session keeps the original transcript and
records the exact compacted context separately for resume. If the summary
request is interrupted, Kestrel keeps the previous context. When compacting an
already summarized conversation, it sends the previous summary once, in the
conversation data rather than the system instructions. Both automatic and manual
summaries use the session's thinking level, including `off`.

## Large tool results

A tool result over 64 KB is never lost: the full text is written under
`~/Library/Application Support/harness/outputs`, the message keeps the first part
plus a note with the call ID. On macOS, `tools.read_output` inside Codemode
pages the rest by line. With no store configured the note says the output was truncated and
stops there.
