# Tools and extensions

[Kestrel](../README.md#documentation)

Neither executable asks for tool approvals or confines files to the working
directory. Tools run as the current OS user, without elevating privileges.
Use only prompts and tools you trust. Both executables reject the old
`--approve` flag instead of silently ignoring it.

A shell command can set `after_success: true` to run only after all earlier calls in that model turn succeed.
With a full host gate and explicit `scriptShell` opt-in, writable RPC sessions can call `tools.shell` from Codemode.
The host still reviews each nested operation. Only opt side-effect-free host reads into `parallelRead`;
writes and shell commands are ordered barriers.

## Codemode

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

### Writing scripts

The tool takes a `script` string containing an async JavaScript function body.
For example, a script can read two files in parallel and return only their sizes:

```js
const files = await Promise.all([
  tools.read({ path: "README.md" }),
  tools.read({ path: "Package.swift" }),
]);
return files.map(file => file.length);
```

### Reading files and searching

`tools.read({path: "src/main.py", from: "def run("})` starts at the first line
containing that exact, case-sensitive text and returns up to 80 lines with line
numbers in the footer. Use `limit` to change the page size or `offset` instead
of `from` to start at a known line. After a successful write or changed edit,
the completion header notes when the workspace and its parents have no `.git`
entry. The script's returned text is unchanged.

`search` runs ripgrep so locating a line costs a few hundred bytes instead of a
whole file. If the matches fit in the preview on their own, the tool can drop
implicit surrounding context rather than hide matches. Set `context` explicitly
to include surrounding lines within the preview limit. `edit` takes `replace_all`
so a rename is one call. An edit that validates but leaves the same file bytes
reports `unchanged` and does not rewrite the file.

### Execution limits

Scripts call `tools.read`, `tools.search`, `tools.edit`, `tools.write`, and
`tools.read_output`. `await` sequences dependent calls. Batches containing an
edit or write run in order. Tool failures reject the promise; use
`Promise.allSettled` to keep successful results. `text()`, `console.log()` and
`return` are the only output sent back to the model. Scripts have a 30-second
default timeout, configurable with `timeout_ms`, and a 128-call limit.
The parent checks the worker's resident memory and stops it if it observes
more than 256 MiB. RPC `abort` stops the worker without waiting for the
script deadline.

The worker has no shell, network, or direct filesystem APIs. Its file tools
have the same access as direct calls. A failed or cancelled script does not
undo changes that already completed. MCP tools, image and model calls, and
a persistent script store aren't available inside scripts.

## Tool execution order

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

## MCP servers

MCP servers are tools too: `--mcp "<command>"` (repeatable) spawns a server,
initializes it, and exposes each of its tools under its own name, with the
server's schema. A tool whose name already exists locally is skipped and named
on stderr, so a server cannot quietly shadow a built-in. `close` takes the child process group down on a clean exit; a
killed host can leave a server running.

A JSON object names a server, so its tools are called `mcp__<name>__<tool>`: `{"name","command":[…],"env":{…}}` starts one, and `{"name","url","headers":{…}}` reaches one over HTTP (the Streamable HTTP transport), sending those headers on every request. A named server's `url`, and its `env` and `headers` values, may hold `${NAME}` or `${NAME:-fallback}`, expanded from Kestrel's own environment at launch, so a secret can travel in the environment instead of on the command line; a variable that is not set stops that server alone, and stderr names the variable, never a value.

A named HTTP server with `"auth":"host"` is one the host signs in to (OAuth): Kestrel holds no refresh token and asks the host for each request's `Authorization` ([`mcp_credential_request`](rpc.md#host-controls)), connecting it once the host can answer; a run's first request waits for it (up to 10 seconds).

`"tools":[…]` offers only those of the server's tools, `"exclude":[…]` every tool but those, `"readOnly":{"writes":[…],"reason":"…"}` keeps its write tools from running (each is still offered, and a call is answered with `reason`, its `{tool}` the tool's name, without reaching the server; a write is a tool whose name, with every character but letters, digits and `_` read as `_`, matches a `writes` pattern, `*` matching anything, or with none given any tool the server doesn't mark `readOnlyHint`), `"timeout"` (seconds) replaces `--mcp-timeout` for that server, and `"cwd"` (relative to `--cwd`) is the folder a stdio server starts in.

A command given as a JSON array (`--mcp '["/path with spaces/server","--flag"]'`) is used word for word, and `--mcp-timeout <seconds>` (default 30) is how long one call may take, for a server whose tools wait on a person.

## Skills

`skill` loads a procedure from `<directory>/<name>/SKILL.md` on demand: the
prompt carries only each skill's name and description, and the tool returns the
body. Pass `--skills <dir>` to either binary to enable it.

## Subagents

`subagent` runs a nested loop with its own history and the same tools, streams
its text as tool output, and returns only its final answer, so the parent's
context stays small. It is off by default: `harness-rpc --subagents` adds it,
built from the parent's tool list so a child cannot spawn another child.
