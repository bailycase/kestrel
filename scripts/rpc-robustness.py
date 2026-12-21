#!/usr/bin/env python3
"""Robustness checks for harness-rpc's JSONL protocol on stdio.

    scripts/rpc-robustness.py [--binary PATH] [--timeout SECONDS] [--verbose]
Each case feeds the server bad input, then requires a get_state to succeed
within the timeout: the process is alive and the session is readable. Key
variables are scrubbed, so any prompt fails as authentication. Exits 1 on any
failure.
"""

import argparse, json, os, queue, shutil, subprocess, sys, tempfile, threading, time
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BINARY = os.path.join(ROOT, ".build", "debug", "harness-rpc")
KEY_VARS = ("HARNESS_API_KEY", "DEEPSEEK_API_KEY", "OPENAI_API_KEY")
STOP, VERBOSE = object(), False

class CheckFailed(AssertionError): pass
class ProtocolError(RuntimeError): pass

def require(condition, message):
    if not condition:
        raise CheckFailed(message)

def log(message):
    if VERBOSE:
        print(f"      {message}", flush=True)

class Server:
    """One harness-rpc process; reader threads feed parsed records to queues.

    stdout is read with binary readline (LF only); never select() on it.
    """

    def __init__(self, binary, session_dir, timeout, *, args=(), env=None, stderr=subprocess.DEVNULL):
        self.timeout = timeout
        self.responses, self.events, self.next_id = queue.Queue(), queue.Queue(), 0
        # Prompts must fail as authentication, never reach a real provider.
        environment = {k: v for k, v in os.environ.items() if k not in KEY_VARS}
        environment.update(env or {})
        self.process = subprocess.Popen(
            [binary, "--session-dir", session_dir, *args], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=stderr, cwd=ROOT, env=environment)
        self.readers = [threading.Thread(target=self._read_stdout, daemon=True)]
        for reader in self.readers:
            reader.start()

    def _read_stdout(self):
        try:
            while True:
                raw = self.process.stdout.readline()
                if not raw:
                    break
                line = raw.strip()
                if not line:
                    continue
                try:
                    record = json.loads(line)
                except (ValueError, UnicodeDecodeError) as error:
                    record = {"type": "malformed", "error": str(error),
                              "raw": line[:200].decode("utf-8", "replace")}
                log(f"recv {json.dumps(record, sort_keys=True)[:300]}")
                target = self.responses if record.get("type") == "response" else self.events
                target.put(record)
        finally:
            self.responses.put(STOP)
            self.events.put(STOP)

    def send_raw(self, payload):
        payload = payload.encode() if isinstance(payload, str) else payload
        if not payload.endswith(b"\n"):
            payload += b"\n"
        log(f"send {payload[:300].decode('utf-8', 'replace').rstrip()}")
        errors = []
        def write():
            try:
                self.process.stdin.write(payload)
                self.process.stdin.flush()
            except (OSError, ValueError) as error:
                errors.append(error)

        writer = threading.Thread(target=write, daemon=True)
        writer.start()
        writer.join(self.timeout)
        if writer.is_alive():
            self.process.kill()
            raise ProtocolError(f"timed out writing {len(payload)} bytes")
        if errors:
            raise ProtocolError(f"cannot write: {errors[0]}")

    def send(self, command):
        self.next_id += 1
        request_id = str(self.next_id)
        self.send_raw(json.dumps(dict(command, id=request_id)))
        return request_id

    def wait_responses(self, wanted, timeout=None):
        # None in wanted means the next response without an id.
        wanted, found = set(wanted), {}
        deadline = time.monotonic() + (timeout or self.timeout)
        while wanted:
            try:
                record = self.responses.get(timeout=max(deadline - time.monotonic(), 0))
            except queue.Empty:
                raise TimeoutError("timed out waiting for a response") from None
            if record is STOP:
                raise ProtocolError(f"harness-rpc exited with {self.process.poll()}")
            require(record.get("type") != "malformed", f"unreadable record: {record}")
            key = record.get("id")
            if key in wanted or (key is None and None in wanted):
                found[key], wanted = record, wanted - {key}
        return found

    def call(self, command, timeout=None):
        request_id = self.send(command)
        return self.wait_responses([request_id], timeout)[request_id]

    def get_state(self):
        response = self.call({"type": "get_state"})
        require(response.get("success") is True,
                f"get_state failed: {response.get('error')!r}")
        require(isinstance(response.get("data"), dict), "get_state returned no data object")
        return response["data"]

    def wait_settled(self, timeout, *, aborted=None):
        deadline = time.monotonic() + timeout
        while True:
            try:
                event = self.events.get(timeout=max(deadline - time.monotonic(), 0))
            except queue.Empty:
                return False
            if event is STOP:
                return False
            if event.get("type") == "agent_settled":
                if aborted is not None:
                    require(event.get("aborted") is aborted, "incorrect abort status")
                return True

    def close(self):
        self.process.kill()
        self.process.wait(timeout=5)

def reject(response, what):
    require(response.get("success") is False,
            f"{what}: expected a failed response, got success={response.get('success')!r}")
    error = response.get("error")
    require(isinstance(error, str) and error, f"{what}: failed response carried no error")
    return error

def raw_case(payload, what):
    def check(server):
        server.send_raw(payload)
        return f"rejected: {reject(server.wait_responses([None])[None], what)!r}"
    return check

def quiesce(server, timeout=None):
    response = server.call({"type": "abort"})
    require(isinstance(response.get("success"), bool), "abort response has no success flag")
    return server.wait_settled(timeout or min(5.0, server.timeout))

def case_unknown_command(server):
    error = reject(server.call({"type": "definitely_not_a_command"}), "unknown command")
    require("unsupported command" in error, f"unexpected error: {error!r}")
    return f"failed response: {error!r}"

def case_wrong_typed_field(server):
    response = server.call({"type": "prompt", "message": 42})
    detail = (f"refused: {response.get('error')!r}"
              if response.get("success") is False
              else f"accepted as {(response.get('data') or {}).get('disposition')!r}")
    quiesce(server)
    return detail

def case_long_line(server):
    padding = "x" * (1024 * 1024)
    request_id = server.send({"type": "definitely_not_a_command", "padding": padding})
    response = server.wait_responses([request_id])[request_id]
    return f"{len(padding) >> 20} MiB line failed cleanly: {reject(response, '1 MiB line')!r}"

def case_abort_idle(server):
    response = server.call({"type": "abort"})
    require(isinstance(response.get("success"), bool), "abort response has no success flag")
    return "idle abort succeeded" if response["success"] else f"idle abort refused cleanly: {response.get('error')!r}"

def case_two_prompts_abort(server):
    ids = [server.send({"type": "prompt", "message": f"robustness prompt {n}"}) for n in (1, 2)]
    ids.append(server.send({"type": "abort"}))
    responses = server.wait_responses(ids)
    require(all(isinstance(r.get("success"), bool) for r in responses.values()),
            "a prompt or abort response has no success flag")
    first, second, abort = (responses[request_id] for request_id in ids)
    # The first prompt claims the run. A second prompt with no streamingBehavior
    # must be refused while that run is live, not acknowledged and then dropped.
    require(first.get("success") is True, f"first prompt failed: {first.get('error')!r}")
    require(second.get("success") is False,
            "the second prompt was acknowledged while a run was live")
    require("in flight" in str(second.get("error", "")).lower(),
            f"the second prompt failed without saying why: {second.get('error')!r}")
    require(server.wait_settled(server.timeout), "aborted prompt did not settle")
    history = server.call({"type": "get_messages"})["data"]["messages"]
    asked = [m for m in history if m.get("role") == "user"]
    require(len(asked) == 1 and asked[0]["content"][0]["text"] == "robustness prompt 1",
            "only the accepted prompt should reach history")
    require(server.get_state()["messageCount"] == len(history), "state and settled transcript disagree")
    return (f"first started, second refused: {second.get('error')!r}, "
            f"history={len(history)}, abort={abort.get('success')}")

def case_queries_during_prompt(server):
    ids = [server.send({"type": "prompt",
                        "message": "robustness: this prompt has no credentials"}),
           server.send({"type": "get_messages"}),
           server.send({"type": "get_session_stats"})]
    responses = server.wait_responses(ids)
    prompt, messages, stats = (responses[request_id] for request_id in ids)
    require(messages.get("success") is True and stats.get("success") is True,
            f"a query failed: messages={messages.get('error')!r}, stats={stats.get('error')!r}")
    require(isinstance(messages.get("data"), dict) and isinstance(stats.get("data"), dict),
            "a query returned no data object")
    require(isinstance(prompt.get("success"), bool), "prompt response has no success flag")
    listed = (messages.get("data") or {}).get("messages")
    require(isinstance(listed, list), "get_messages.data.messages is not a list")
    total = (stats.get("data") or {}).get("totalMessages")
    require(isinstance(total, int), f"totalMessages was {total!r}")
    quiesce(server)
    return f"get_messages and stats answered ({len(listed)} messages, total {total})"

def run_case(name, function, server, session_id):
    failure, detail = None, ""
    try:
        detail = function(server)
    except (CheckFailed, ProtocolError, TimeoutError, OSError) as error:
        failure = str(error) or error.__class__.__name__
    # Requirement after every case: a normal command still gets a normal answer.
    try:
        state = server.get_state()
        require(state.get("sessionId") == session_id, f"sessionId changed to {state.get('sessionId')!r}")
        count, streaming = state.get("messageCount"), state.get("isStreaming")
        require(isinstance(count, int) and count >= 0 and isinstance(streaming, bool),
                f"messageCount was {count!r}, isStreaming was {streaming!r}")
    except (CheckFailed, ProtocolError, TimeoutError, OSError) as error:
        state_failure = f"get_state after the case failed: {error}"
        failure = f"{failure}; {state_failure}" if failure else state_failure
    if failure:
        print(f"FAIL  {name}: {failure}")
        return False
    print(f"PASS  {name}: {detail}; get_state ok (messageCount {count})")
    return True

CASES = [
    ("non-JSON line", raw_case(b"this is not json", "non-JSON line")),
    ("JSON array", raw_case(b'["not", "an", "object"]', "JSON array")),
    ("object without type", raw_case(b'{"foo": "bar"}', "object without type")),
    ("unknown command type", case_unknown_command),
    ("prompt with numeric message", case_wrong_typed_field),
    ("empty command object", raw_case(b"{}", "empty command object")),
    ("1 MiB JSON line", case_long_line),
    ("abort while idle", case_abort_idle),
    ("two prompts then abort", case_two_prompts_abort),
    ("queries during failing prompt", case_queries_during_prompt),
    ("invalid UTF-8 on stdin", raw_case(b"\xff\xfe\x80\x81", "invalid UTF-8")),
]

def history_fixture(directory, session_id, *, turns=1, payload="résumé / file\nsecond line\u2028end"):
    # A committed native session and the corresponding public RPC message shapes.
    def text(value):
        return {"type": "text", "text": value}

    header = {"format": "swift-agent-harness/session", "version": 1, "id": session_id,
              "workingDirectory": os.path.realpath(ROOT).removeprefix("/private") if sys.platform == "darwin" else os.path.realpath(ROOT), "createdAt": 0}
    messages, expected = [], []
    for i in range(turns):
        prompt = f"read fixture {i}"
        args = {"path": "source/é.py", "line": 1.5, "flags": [True, None]}
        call = {"id": f"read_{i}", "name": "read"}
        tool = {"callID": call["id"], "name": "read", "content": payload, "isError": i % 2 == 1}
        messages.extend([
            {"role": "user", "text": prompt},
            {"role": "assistant", "assistant": {"text": "Reading it.", "finishReason": "tool_calls",
                                                "toolCalls": [dict(call, arguments=json.dumps(args))]}},
            {"role": "tool", "tool": tool},
            {"role": "assistant", "assistant": {"text": "Done.", "finishReason": "stop", "toolCalls": []}},
        ])
        expected.extend([
            {"role": "user", "content": [text(prompt)]},
            {"role": "assistant", "content": [text("Reading it."), dict(call, type="toolCall", arguments=args)],
             "stopReason": "toolUse"},
            {"role": "toolResult", "toolCallId": tool["callID"], "toolName": "read", "isError": tool["isError"],
             "content": [text(payload)]},
            {"role": "assistant", "content": [text("Done.")], "stopReason": "stop"},
        ])
    with open(os.path.join(directory, f"{session_id}.harness-session"), "w", encoding="utf-8") as file:
        for record in (header, {"messages": {"_0": messages}}):
            file.write(json.dumps(record) + "\n")
    return expected


def check_command_framing(binary, directory, timeout):
    # One write contains blank lines and multiple commands, including raw
    # Unicode separators that are not JSONL boundaries and a final line at EOF.
    unicode_id = "cafe\u0301\u2028middle\u2029last"
    command = json.dumps({"type": "get_state", "id": unicode_id}, ensure_ascii=False).encode()
    raw = (b"\n\t\r\n \t" + command + b" \t\r\n"
           b'{"type":"get_state","id":"bad \xff utf8"}\n'
           b'{"type":"get_state","id":"at-eof"}')
    try:
        result = subprocess.run([binary, "--no-session"], cwd=directory, input=raw,
                                capture_output=True, timeout=timeout)
        records = [json.loads(line) for line in result.stdout.split(b"\n") if line]
    except (subprocess.TimeoutExpired, ValueError) as error:
        raise CheckFailed(f"could not read framed commands: {error}") from error
    require(result.returncode == 0, f"unexpected exit: {result.returncode}")
    require([(r.get("id"), r.get("command"), r.get("success")) for r in records] == [
        (value, "get_state", True) for value in (unicode_id, "bad \ufffd utf8", "at-eof")
    ], f"incorrectly framed commands: {records}")


def check_saved_history_response(binary, directory, timeout):
    # Make the reply larger than a pipe buffer and keep byte-sensitive Unicode.
    payload = "résumé / file\ncafe\u0301\u2028end\n" * 4096
    expected = history_fixture(directory, "history-wire", turns=2, payload=payload)
    server = Server(binary, directory, timeout, args=["--session-id", "history-wire"])
    try:
        key = server.send({"type": "get_messages"})
        server.send_raw('{"type":"get_messages"}')
        replies = server.wait_responses([key, None])
        # A host also gets each message's time, and an assistant's provider, model and usage.
        def shown(reply):
            messages = reply["data"]["messages"]
            times = [message["timestamp"] for message in messages]
            require(times == sorted(set(times)), "history times are not unique and ordered")
            kept = ("role", "content", "stopReason", "toolCallId", "toolName", "isError")
            return dict(reply, data={"messages": [{k: m[k] for k in kept if k in m} for m in messages]})
        reply = {"type": "response", "command": "get_messages", "success": True, "data": {"messages": expected}}
        require(shown(replies[key]) == dict(reply, id=key), "history response changed on the wire")
        require(shown(replies[None]) == reply, "id-less history response changed on the wire")
        roles = {"userMessages": 2, "assistantMessages": 4, "toolResults": 2, "totalMessages": 8}
        for _ in range(2):
            stats = server.call({"type": "get_session_stats"})
            require(stats["success"] and all(stats["data"].get(key) == count for key, count in roles.items()),
                    "session stats do not match restored history")
    finally:
        server.close()


def check_live_tool_arguments(binary, directory, timeout):
    """A reused tool ID must not carry old arguments to any RPC event."""
    contents = ("café\n", "cafe\u0301\n")
    direct = [{"path": "write.txt", "content": value} for value in contents]
    is_mac = sys.platform == "darwin"
    values = ([{"script": "return await tools.write(" + json.dumps(args, ensure_ascii=False) + ");"}
               for args in direct] if is_mac else direct)
    # OpenAI's prompt cache fields go to OpenAI only; a compatible service may reject them.
    cache_hints = []

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            cache_hints.extend(sorted({"prompt_cache_key", "prompt_cache_retention"} & request.keys()))
            cache_hints.extend(h for h in ("session-id", "x-client-request-id") if self.headers.get(h))
            messages = request["messages"]
            writes = sum(m["role"] == "tool" for m in messages)
            if writes < len(values):
                args = json.dumps(values[writes], ensure_ascii=False)
                delta = {"tool_calls": [{"index": 0, "id": "write_fixture", "function": {
                    "name": "codemode" if is_mac else "write", "arguments": args}}]}
                finish = "tool_calls"
            else:
                delta, finish = {"content": "saved"}, "stop"
            body = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with tempfile.TemporaryDirectory(dir=directory) as workspace, ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "live-arguments", "--cwd", workspace,
                        "--api-key", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "write the fixture twice"})["success"], "prompt refused")
            args_by_event = {kind: [] for kind in ("toolcall_end", "message_end", "tool_execution_start", "turn_end")}
            deadline = time.monotonic() + timeout
            while True:
                event = server.events.get(timeout=max(0, deadline - time.monotonic()))
                require(event is not STOP, "RPC process exited during write")
                kind = event["type"]
                if kind == "agent_settled":
                    require(not event["aborted"], "run aborted")
                    break
                delta = event.get("assistantMessageEvent", {})
                if delta.get("type") == "toolcall_end":
                    args_by_event["toolcall_end"].append(delta["toolCall"].get("arguments"))
                if kind in ("message_end", "turn_end"):
                    for part in (event.get("message") or {}).get("content", []):
                        if part.get("type") == "toolCall":
                            args_by_event[kind].append(part.get("arguments"))
                if kind == "tool_execution_start":
                    args_by_event[kind].append(event.get("args"))
            for kind, observed in args_by_event.items():
                require(observed == values, f"{kind} sent incorrect tool arguments: {observed!r}")
            with open(os.path.join(workspace, "write.txt"), "rb") as written:
                require(written.read() == contents[-1].encode(), "tool did not write the second value")
            require(not cache_hints, f"a compatible endpoint received OpenAI cache hints: {cache_hints}")
        finally:
            server.close()
            stub.shutdown()


def check_child_mode(binary, directory, timeout):
    """A helper reports its tools, asks its parent, refuses long sleeps, pauses, takes notes and starts from a seed."""
    calls = [("shepherd_parent_message", {"message": "Which file?", "needsReply": True, "options": ["a", "b"], "short": "which  file"}),
             ("shell", {"command": "sleep 120"})]

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            names = {t["function"]["name"] for t in request.get("tools", [])}
            done = sum(m["role"] == "tool" for m in request["messages"])
            if done < len(calls):
                name, args = calls[done]
                delta = {"tool_calls": [{"index": 0, "id": f"call{done}", "function": {"name": name, "arguments": json.dumps(args)}}]}
                finish = "tool_calls"
            else:
                delta, finish = {"content": "tools: " + ",".join(sorted(names))}, "stop"
            body = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with tempfile.TemporaryDirectory(dir=directory) as workspace, ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        endpoint = ["--api-key", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"]
        server = Server(binary, directory, timeout, args=["--session-id", "child-mode", "--cwd", workspace, "--child",
                        "--tools", "read,grep,bash,shepherd_parent_message,wait,nonesuch", *endpoint])
        try:
            report = server.events.get(timeout=timeout)
            require(report.get("type") == "extension_ui_request" and report.get("method") == "notify", f"no tool report first: {report}")
            require(json.loads(report["message"]) == {"shepherdChildTools": ["read", "grep", "bash", "shepherd_parent_message", "wait"]},
                    f"wrong tool report: {report['message']}")
            capabilities = server.call({"type": "get_capabilities"})["data"]
            require(capabilities.get("child") is True and capabilities.get("customMessages") is True, f"capabilities: {capabilities}")
            require(server.call({"type": "prompt", "message": "start"})["success"], "prompt refused")
            ends, answer = {}, None
            deadline = time.monotonic() + timeout
            while True:
                event = server.events.get(timeout=max(0, deadline - time.monotonic()))
                require(event is not STOP, "RPC process exited")
                if event["type"] == "tool_execution_end":
                    ends[event["toolName"]] = event
                if event["type"] == "message_end" and event["message"].get("role") == "assistant" and event["message"].get("stopReason") == "stop":
                    answer = "".join(p.get("text", "") for p in event["message"]["content"])
                if event["type"] == "agent_settled":
                    break
            asked = json.loads(ends["shepherd_parent_message"]["result"]["content"][0]["text"])
            require(asked == {"shepherdParentMessage": "Which file?", "needsReply": True, "options": ["a", "b"], "short": "which file"},
                    f"question record: {asked}")
            refused = ends["shell"]["result"]["content"][0]["text"]
            require(ends["shell"]["isError"] and "sleeps for a minute or more" in refused, f"long sleep ran: {refused}")
            require(answer == "tools: read,read_output,search,shell,shepherd_parent_message,wait", f"offered tools: {answer}")
            paused = server.call({"type": "prompt", "message": "/shepherd-child-pause", "streamingBehavior": "steer"})
            require(paused.get("success") and paused["data"]["disposition"] == "command", f"pause: {paused}")
            require(server.call({"type": "prompt", "message": "/shepherd-child-continue"})["success"], "continue refused")
            noted = server.call({"type": "custom_message", "content": "a quiet note", "customType": "shepherd-child", "display": False,
                                 "deliverAs": "context"})
            require(noted.get("data", {}).get("disposition") == "appended", f"note: {noted}")
            messages = server.call({"type": "get_messages"})["data"]["messages"]
            note = messages[-1]
            require(note.get("role") == "custom" and note.get("display") is False and note.get("content") == "a quiet note", f"note row: {note}")
        finally:
            server.close()
        seed = os.path.join(workspace, "seed.jsonl")
        with open(seed, "w") as handle:
            for message in [{"role": "user", "content": [{"type": "text", "text": "seeded question"}]},
                            {"role": "assistant", "content": [{"type": "text", "text": "seeded answer"}], "stopReason": "stop"},
                            {"role": "assistant", "content": [{"type": "toolCall", "id": "open", "name": "read", "arguments": {}}], "stopReason": "toolUse"}]:
                handle.write(json.dumps(message) + "\n")
        server = Server(binary, directory, timeout, args=["--session-id", "child-seeded", "--cwd", workspace, "--seed-messages", seed, *endpoint])
        try:
            texts = ["".join(p.get("text", "") for p in m.get("content", [])) for m in server.call({"type": "get_messages"})["data"]["messages"]]
            require(texts == ["seeded question", "seeded answer"], f"seeded transcript: {texts}")
        finally:
            server.close()
            stub.shutdown()


def check_shell_has_private_input(binary, directory, timeout):
    results = queue.Queue()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
            last = messages[-1]
            if last["role"] == "tool":
                results.put(last["content"])
                delta, finish = {"content": "shell fixture finished"}, "stop"
            else:
                # An open pipe blocks read; EOF should be immediate. A second
                # read checks that commands can still redirect their own input.
                command = ('if IFS= read -r value; then exit 2; fi\n'
                           'IFS= read -r value <<\'INPUT\'\nfixture input\nINPUT\n'
                           'printf "%s\\n" "$value"')
                delta = {"tool_calls": [{"index": 0, "id": "fixture_input", "function": {
                    "name": "shell", "arguments": json.dumps({"command": command, "timeout": 1})}}]}
                finish = "tool_calls"
            body = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "shell-input", "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "check tool input"})["success"], "prompt refused")
            output = results.get(timeout=timeout)
            require(output.rstrip() == "exit code: 0\nfixture input", f"unexpected shell result: {output!r}")
            require(server.wait_settled(timeout, aborted=False), "shell run did not settle")
            history = server.call({"type": "get_messages"})["data"]["messages"]
            require(history[-1]["content"] == [{"type": "text", "text": "shell fixture finished"}],
                    "RPC lost the final answer after running the shell")
        finally:
            server.close()
            stub.shutdown()


def check_host_tool_callbacks(binary, directory, timeout):
    requests = queue.Queue()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
            requests.put(messages)
            if messages[-1]["role"] == "tool":
                delta, finish = {"content": "callback verified"}, "stop"
            else:
                prompt = messages[-1]['content']
                name = 'codemode' if prompt == 'script fixture' else 'host_fixture'
                labels = ("reply", "timeout") if prompt == "exercise deadlines" else ("single",)
                delta = {"tool_calls": [
                    {"index": index, "id": f"fixture-{label}", "type": "function",
                     "function": {"name": name, "arguments": json.dumps({"label": label} if name == "host_fixture" else {
                         "script": "return [typeof tools.host_fixture, typeof tools.shell, await tools.lookup({key:42})]"})}}
                    for index, label in enumerate(labels)
                ]}
                finish = "tool_calls"
            frame = json.dumps({"choices": [{"delta": delta, "finish_reason": finish}]})
            body = f"data: {frame}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "callback-wire", "--api-key", "fixture",
                        "--host-tool-timeout", "1", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            tools = [{"name": "host_fixture", "description": "Fixture hosted outside the process",
                      "parameters": {"type": "object"}}]
            require(server.call({"type": "register_tools", "tools": tools})["success"], "tools not registered")
            require(server.call({"type": "prompt", "message": "exercise abort"})["success"], "prompt refused")
            require(requests.get(timeout=timeout)[-1]["role"] == "user", "missing abort prompt")
            wait_event(server, lambda row: row.get("type") == "tool_request")
            require(server.call({"type": "abort"})["success"], "could not abort pending host call")
            require(server.wait_settled(timeout, aborted=True), "aborted host call did not settle")

            for flag, expected in [(True, True), (1, False)]:
                require(server.call({"type": "prompt", "message": "run fixture"})["success"], "prompt refused")
                require(requests.get(timeout=timeout)[-1]["role"] == "user", "missing prompt")
                call = wait_event(server, lambda row: row.get("type") == "tool_request")
                key = call["id"]
                require(call.get("toolCallId") == "fixture-single", f"request names no model call: {call}")
                partial = "working\né 🎈"
                server.send_raw(json.dumps({"type": "tool_output", "id": key, "chunk": partial}))
                require(server.wait_responses([key])[key]["success"], "chunk refused")
                update = wait_event(server, lambda row: row.get("type") == "tool_execution_update")
                require(update["partialResult"]["content"] == [{"type": "text", "text": partial}], "chunk changed")

                content = "fixture é 🎈\n" * 2000
                if expected:
                    malformed = json.dumps({"type": "tool_response", "id": key, "content": "wrong", "extra": "\ud800"})
                    server.send_raw(malformed)
                    reject(server.wait_responses([None])[None], "callback with invalid Unicode")
                server.send_raw(json.dumps({"type": "tool_response", "id": key, "content": content, "isError": flag}))
                require(server.wait_responses([key])[key]["success"], "callback refused")
                end = wait_event(server, lambda row: row.get("type") == "tool_execution_end")
                require(end["isError"] is expected, "non-Boolean error flag changed the result")
                require(end["result"]["content"] == [{"type": "text", "text": content}], "result changed")
                messages = requests.get(timeout=timeout)
                require(messages[-1]["content"] == content, "callback content changed on the provider request")
                require(server.wait_settled(timeout, aborted=False), "run did not settle")
                history = server.call({"type": "get_messages"})["data"]["messages"]
                require(history[-1]["content"] == [{"type": "text", "text": "callback verified"}], "final answer lost")

            # Let a wake for an earlier completed call precede the next batch's deadline.
            time.sleep(0.15)
            require(server.call({"type": "prompt", "message": "exercise deadlines"})["success"], "prompt refused")
            require(requests.get(timeout=timeout)[-1]["role"] == "user", "missing deadline prompt")
            ids = {}
            for _ in range(2):
                call = wait_event(server, lambda row: row.get("type") == "tool_request")
                ids[call["arguments"]["label"]] = call["id"]
            require(ids.keys() == {"reply", "timeout"}, "both host calls must be pending together")
            content, failure = "answered in time", "the host did not answer the tool call"
            server.send_raw(json.dumps({"type": "tool_response", "id": ids["reply"], "content": content}))
            require(server.wait_responses([ids["reply"]])[ids["reply"]]["success"], "callback refused")
            results = {}
            for _ in range(2):
                end = wait_event(server, lambda row: row.get("type") == "tool_execution_end")
                results[end["toolCallId"]] = (end["isError"], end["result"]["content"])
            require(results == {"fixture-reply": (False, [{"type": "text", "text": content}]),
                                "fixture-timeout": (True, [{"type": "text", "text": failure}])},
                    "reply or deadline changed the other pending call")
            require([m["content"] for m in requests.get(timeout=timeout)[-2:]] == [content, failure],
                    "host results did not reach the model in call order")
            require(server.wait_settled(timeout, aborted=False), "timed-out host call did not settle")
            before = server.call({"type": "get_messages"})["data"]["messages"]
            key = ids["timeout"]
            server.send_raw(json.dumps({"type": "tool_response", "id": key, "content": "too late"}))
            require(server.wait_responses([key])[key]["success"], "late response acknowledgement changed")
            after = server.call({"type": "get_messages"})["data"]["messages"]
            require(after == before, "late host reply changed the conversation")
            for reserved in ('read', 'shell', 'codemode', '__proto__'):
                tool = dict(tools[0], name=reserved, codemode=True)
                reject(server.call({'type':'register_tools', 'tools':[tool]}), 'reserved script tool')
            tool = dict(tools[0], name='lookup', codemode=True)
            require(server.call({'type':'register_tools', 'tools':[tool]})['success'], 'script registration failed')
            require(server.call({'type':'prompt', 'message':'script fixture'})['success'], 'script refused')
            requests.get(timeout=timeout)
            call = wait_event(server, lambda row: row.get('type') == 'tool_request')
            require(call['toolName'] == 'lookup' and call['arguments'] == {'key':42}, 'incorrect callback')
            server.send_raw(json.dumps({'type':'tool_response', 'id':call['id'], 'content':'found'}))
            result = requests.get(timeout=timeout)[-1]['content']
            require(result == 'Script completed\n["undefined","undefined","found"]', 'script allowlist or result changed')
            require(server.wait_settled(timeout, aborted=False), 'script did not settle')
        finally:
            server.close()
            stub.shutdown()


def check_host_tool_blocks_and_cancel(binary, directory, timeout):
    """Host tools registered before the first prompt: an answer in blocks carries its picture to the model and the
    host, and an abort while a call waits tells the host to stop it (`tool_cancel`); its late answer changes nothing."""
    seen = queue.Queue()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = body["messages"]
            seen.put((messages, [t["function"]["name"] for t in body.get("tools", [])]))
            if messages[-1]["role"] in ("tool", "user") and any(m["role"] == "tool" for m in messages[-3:]):
                delta, finish = {"content": "seen"}, "stop"
            else:
                name = "host_picture" if messages[-1]["content"] == "picture" else "host_slow"
                delta = {"tool_calls": [{"index": 0, "id": "call-" + name, "type": "function",
                                         "function": {"name": name, "arguments": "{}"}}]}
                finish = "tool_calls"
            frame = json.dumps({"choices": [{"delta": delta, "finish_reason": finish}]})
            body = f"data: {frame}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "host-blocks", "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            capabilities = server.call({"type": "get_capabilities"})["data"]
            require(capabilities.get("hostToolBlocks") is True and capabilities.get("hostToolCancel") is True,
                    f"capabilities do not say so: {capabilities!r}")
            tools = [{"name": name, "description": "Fixture hosted outside the process", "parameters": {"type": "object"}}
                     for name in ("host_picture", "host_slow")]
            require(server.call({"type": "register_tools", "tools": tools})["success"], "tools not registered before the first prompt")

            require(server.call({"type": "prompt", "message": "picture"})["success"], "prompt refused")
            _, offered = seen.get(timeout=timeout)
            require({"host_picture", "host_slow"} <= set(offered), f"the host tools were not offered: {offered!r}")
            call = wait_event(server, lambda row: row.get("type") == "tool_request")
            require(call["toolName"] == "host_picture", f"incorrect callback {call!r}")
            content = [{"type": "text", "text": "the window"}, {"type": "image", "data": "aGk=", "mimeType": "image/png"}]
            server.send_raw(json.dumps({"type": "tool_response", "id": call["id"], "content": content, "isError": False}))
            require(server.wait_responses([call["id"]])[call["id"]]["success"], "callback refused")
            end = wait_event(server, lambda row: row.get("type") == "tool_execution_end")
            shown = end["result"]["content"]
            require([block["type"] for block in shown] == ["text", "image"] and shown[0]["text"] == "the window",
                    f"the host was shown {shown!r}")
            messages, _ = seen.get(timeout=timeout)
            result = [m for m in messages if m["role"] == "tool"][-1]
            require(result["content"] == "the window", f"the tool answered {result['content']!r}")
            pictures = [m for m in messages if m["role"] == "user" and isinstance(m["content"], list)]
            require(pictures and pictures[-1]["content"][-1]["image_url"]["url"] == "data:image/png;base64,aGk=",
                    "the tool's picture did not reach the model")
            require(server.wait_settled(timeout, aborted=False), "the run did not settle")

            require(server.call({"type": "prompt", "message": "slow"})["success"], "prompt refused")
            seen.get(timeout=timeout)
            call = wait_event(server, lambda row: row.get("type") == "tool_request")
            require(call["toolName"] == "host_slow", f"incorrect callback {call!r}")
            require(server.call({"type": "abort"})["success"], "could not abort the waiting call")
            cancel = wait_event(server, lambda row: row.get("type") == "tool_cancel")
            # The run's own cancellation may reach the call before the abort's sweep does; either tells the host.
            require(cancel.get("id") == call["id"] and cancel.get("reason") in ("aborted", "cancelled"), f"incorrect cancel {cancel!r}")
            require(server.wait_settled(timeout, aborted=True), "the aborted call did not settle")
            before = server.call({"type": "get_messages"})["data"]["messages"]
            server.send_raw(json.dumps({"type": "tool_response", "id": call["id"], "content": [{"type": "text", "text": "late"}]}))
            require(server.wait_responses([call["id"]])[call["id"]]["success"], "late answer acknowledgement changed")
            require(server.call({"type": "get_messages"})["data"]["messages"] == before, "the late answer changed the conversation")
        finally:
            server.close()
            stub.shutdown()


def check_context_messages(binary, directory, timeout):
    """Context a host adds without a turn (`context_message`): on an idle thread it is saved and shown as a hidden custom
    message at once, and the next request carries it; during a run it joins after the tool batch, and one added after the
    last tool call joins as the run ends without another request."""
    seen = queue.Queue()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
            seen.put(messages)
            if messages[-1]["role"] == "user" and messages[-1]["content"] == "use the tool":
                delta = {"tool_calls": [{"index": 0, "id": "call-host", "type": "function", "function": {"name": "host_wait", "arguments": "{}"}}]}
                finish = "tool_calls"
            else:
                delta, finish = {"content": "noted"}, "stop"
            body = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def context(server, text):
        return server.call({"type": "context_message", "content": text, "customType": "shepherd-peer-report",
                            "details": {"shepherdPeerDeliveryID": 7}})

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "context-wire", "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "get_capabilities"})["data"].get("contextMessages") is True, "capabilities do not say so")
            reject(server.call({"type": "context_message", "content": ""}), "empty context")
            answer = context(server, "report one")
            require(answer["success"] and answer["data"] == {"delivery": "added"}, f"idle context: {answer!r}")
            ended = wait_event(server, lambda row: row.get("type") == "message_end")["message"]
            require(ended["role"] == "custom" and ended["customType"] == "shepherd-peer-report" and ended["display"] is False
                    and ended["content"] == "report one" and ended["details"] == {"shepherdPeerDeliveryID": 7}, f"shown as {ended!r}")
            require(seen.empty(), "context started a turn")
            saved = server.call({"type": "get_messages"})["data"]["messages"]
            require([m["role"] for m in saved] == ["custom"], f"saved {saved!r}")

            tools = [{"name": "host_wait", "description": "Waits for the host", "parameters": {"type": "object"}}]
            require(server.call({"type": "register_tools", "tools": tools})["success"], "tools not registered")
            require(server.call({"type": "prompt", "message": "use the tool"})["success"], "prompt refused")
            first = seen.get(timeout=timeout)
            require([m.get("content") for m in first if m["role"] == "user"] == ["report one", "use the tool"], f"first request {first!r}")
            call = wait_event(server, lambda row: row.get("type") == "tool_request")
            answer = context(server, "report two")
            require(answer["data"] == {"delivery": "queued"}, f"mid-run context: {answer!r}")
            server.send_raw(json.dumps({"type": "tool_response", "id": call["id"], "content": "waited"}))
            second = seen.get(timeout=timeout)
            require(second[-2]["role"] == "tool" and second[-1] == {"role": "user", "content": "report two"}, f"second request {second[-2:]!r}")
            ended = wait_event(server, lambda row: row.get("type") == "message_end" and row["message"]["role"] == "custom")["message"]
            require(ended["content"] == "report two", f"shown as {ended!r}")
            require(server.wait_settled(timeout, aborted=False), "the run did not settle")
            require(seen.empty(), "context asked for another turn")
            roles = [m["role"] for m in server.call({"type": "get_messages"})["data"]["messages"]]
            require(roles == ["custom", "user", "assistant", "toolResult", "custom", "assistant"], f"transcript {roles!r}")
        finally:
            server.close()
            stub.shutdown()


def check_session_recovery(binary, directory, timeout):
    def call(index, name):
        return {"index": index, "id": name, "type": "function",
                "function": {"name": name, "arguments": "{}"}}

    requests = queue.Queue()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = data["messages"]
            requests.put(messages)
            if messages[-1]["content"] == "begin":
                delta = {"tool_calls": [call(0, "slow_fixture"), call(1, "fast_fixture")]}
                finish = "tool_calls"
            else:
                delta, finish = {"content": "recovered"}, "stop"
            chunk = json.dumps({"choices": [{"delta": delta, "finish_reason": finish}]})
            body = f"data: {chunk}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        try:
            options = ["--session-id", "interrupted", "--api-key", "fixture",
                       "--base-url", f"http://127.0.0.1:{stub.server_port}"]
            first = Server(binary, directory, timeout, args=options)
            try:
                tools = [{"name": name, "description": "Fixture hosted outside the process",
                          "parameters": {"type": "object"}} for name in ("slow_fixture", "fast_fixture")]
                require(first.call({"type": "register_tools", "tools": tools})["success"], "tools not registered")
                require(first.call({"type": "prompt", "message": "begin"})["success"], "prompt refused")
                requests.get(timeout=timeout)
                fast = wait_event(first, lambda r: r.get("toolName") == "fast_fixture" and r["type"] == "tool_request")
                first.send_raw(json.dumps({"id": fast["id"], "type": "tool_response", "content": "fast result", "isError": False}))
                wait_event(first, lambda r: r["type"] == "tool_execution_end" and r.get("toolCallId") == "fast_fixture")
            finally:
                first.close()  # Kill the process with the first tool result still missing.

            second = Server(binary, directory, timeout, args=options)
            try:
                state = second.get_state()
                require(state["sessionFile"].endswith("interrupted.harness-session"), "wrong session file")
                require(second.call({"type": "prompt", "message": "continue"})["success"], "resume prompt refused")
                replay = requests.get(timeout=timeout)
                results = [(m["tool_call_id"], m["content"]) for m in replay if m["role"] == "tool"]
                require(len(results) == 2 and results[0][0] == "slow_fixture" and "not rerun" in results[0][1]
                        and results[1] == ("fast_fixture", "fast result"), f"bad replay: {results!r}")
                require(second.wait_settled(timeout), "reopened run did not complete")
            finally:
                second.close()
        finally:
            stub.shutdown()


def check_abort_stalled_provider(binary, directory, timeout):
    arrived, release = threading.Event(), threading.Event()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if request["messages"][-1]["content"] == "wait":
                arrived.set()
                release.wait(timeout)
                return
            body = (b'data: {"choices":[{"delta":{"content":"back"},"finish_reason":"stop"}]}'
                    b'\n\ndata: [DONE]\n\n')
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "stalled", "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "wait"})["success"], "prompt refused")
            require(arrived.wait(timeout), "request did not reach the model")
            require(server.call({"type": "abort"})["success"], "abort refused")
            require(server.wait_settled(min(2, timeout), aborted=True), "abort waited for the silent provider")
            require(not server.get_state()["isStreaming"], "thread is still busy after abort")
            require(server.call({"type": "prompt", "message": "resume"})["success"], "next prompt refused")
            require(server.wait_settled(timeout, aborted=False), "next prompt did not settle")
            result = server.call({"type": "get_messages"})
            require(any(m.get("role") == "assistant" and "back" in str(m.get("content"))
                        for m in result["data"]["messages"]), "next prompt lost its answer")
        finally:
            release.set()
            server.close()
            stub.shutdown()


def check_interrupted_stream(binary, directory, timeout, *, unknown_finish=False):
    requests, release = queue.Queue(), threading.Event()
    retried = threading.Event()
    interruption = (b'data: {"choices":[{"delta":{},"finish_reason":"generation_interrupted"}],'
                    b'"usage":{"prompt_tokens":12,"completion_tokens":2}}\n\ndata: [DONE]\n\n')

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = request["messages"]
            requests.put(messages)
            prompt = messages[-1]["content"]
            interrupted = prompt == "start"
            if interrupted:
                # Even well-formed arguments must not run before the turn has completed.
                delta = {"content": "partial", "tool_calls": [{"index": 0, "id": "unfinished",
                         "function": {"name": "write", "arguments": '{"path":"unexpected.txt","content":"no"}'}}]}
                body = f"data: {json.dumps({'choices': [{'delta': delta}]})}\n\n".encode()
                if unknown_finish:
                    body += interruption
            elif prompt == "retry before content" and not retried.is_set():
                retried.set()
                body = interruption
            else:
                body = (b'data: {"choices":[{"delta":{"content":"recovered"},"finish_reason":"stop"}]}'
                        b'\n\ndata: [DONE]\n\n')
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            disconnect = interrupted and not unknown_finish
            self.send_header("Content-Length", str(len(body) + (100 if disconnect else 0)))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
            if disconnect:
                # Close only after the host has seen the partial response. Closing
                # immediately can lose the first chunk before URLSession delivers it.
                release.wait(timeout)
                self.close_connection = True

    with tempfile.TemporaryDirectory(dir=directory) as workspace, ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        session_id = "unknown-finish" if unknown_finish else "unfinished-stream"
        server = Server(binary, directory, timeout, args=["--session-id", session_id, "--cwd", workspace,
                        "--model", "fixture", "--api-key", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "start"})["success"], "prompt refused")
            deadline = time.monotonic() + timeout
            deltas, errors = [], []
            while True:
                event = server.events.get(timeout=max(0, deadline - time.monotonic()))
                require(event is not STOP, "RPC process exited during the broken stream")
                require(event["type"] != "tool_execution_start", "unfinished tool was dispatched")
                if event["type"] == "agent_settled":
                    break
                assistant = event.get("assistantMessageEvent", {})
                if assistant.get("type") == "text_delta":
                    deltas.append(assistant.get("delta"))
                    release.set()
                if assistant.get("type") == "error":
                    errors.append(assistant.get("error"))
            require(deltas == ["partial"] and len(errors) == 1, f"unexpected incomplete stream: {deltas!r}, {errors!r}")
            if unknown_finish:
                require("generation_interrupted" in errors[0], "provider interruption lost its reason")
            require(requests.qsize() == 1, "partially published response was retried")
            requests.get_nowait()
            require(not os.path.exists(os.path.join(workspace, "unexpected.txt")), "unfinished write ran")

            require(server.call({"type": "prompt", "message": "continue"})["success"], "next prompt refused")
            require(server.wait_settled(timeout, aborted=False), "next prompt did not finish")
            replay = requests.get_nowait()
            require(all(m["role"] not in ("assistant", "tool") for m in replay), "partial response leaked into history")
            result = server.call({"type": "get_messages"})
            require(any(m.get("role") == "assistant" and "recovered" in str(m.get("content"))
                        for m in result["data"]["messages"]), "next prompt lost its answer")

            if unknown_finish:
                require(server.call({"type": "prompt", "message": "retry before content"})["success"], "prompt refused")
                require(server.wait_settled(timeout, aborted=False), "retry did not settle")
                require(requests.qsize() == 2, "pre-content interruption did not retry exactly once")
                require(requests.get_nowait() == requests.get_nowait(), "retry changed the conversation")
                result = server.call({"type": "get_messages"})
                require(result["data"]["messages"][-1]["content"] == [{"type": "text", "text": "recovered"}],
                        "retried answer was lost")
        finally:
            release.set()
            server.close()
            stub.shutdown()


def check_late_usage_is_not_skipped(binary, directory, timeout):
    release = threading.Event()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            body = (b'data: {"choices":[{"delta":{"content":"complete answer"}}]}\n\n'
                    b'data: {"choices":[{"delta":{},"finish_reason":"stop"}],'
                    b'"usage":{"prompt_tokens":12,"completion_tokens":2}}\n\n')
            trailer = (b'data: {"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":4}}\n\n'
                       b'data: [DONE]\n\n')
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body) + len(trailer)))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
            if release.wait(timeout):
                try:
                    self.wfile.write(trailer)
                except OSError:
                    pass  # The old client can close before the final usage arrives.

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "pending-sentinel", "--model", "deepseek-flash",
                        "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "answer"})["success"], "prompt refused")
            wait_event(server, lambda event: event.get("assistantMessageEvent", {}).get("type") == "text_delta")
            release.set()
            require(server.wait_settled(timeout, aborted=False), "complete answer did not settle")
            result = server.call({"type": "get_messages"})
            require(any(m.get("role") == "assistant" and "complete answer" in str(m.get("content"))
                        for m in result["data"]["messages"]), "complete answer was lost")
            tokens = server.call({"type": "get_session_stats"})["data"]["tokens"]
            require(tokens["input"] == 12 and tokens["output"] == 4, "final token usage was lost")
        finally:
            release.set()
            server.close()
            stub.shutdown()


def check_finished_turn_survives_disconnect(binary, directory, timeout):
    release = threading.Event()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            body = (b'data: {"choices":[{"delta":{"content":"complete"}}],'
                    b'"usage":{"prompt_tokens":12,"completion_tokens":1}}\n\n'
                    b'data: {"choices":[{"delta":{"content":" answer"},"finish_reason":"stop"}]}\n\n')
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            # Declare extra bytes so this is a broken HTTP body, not a clean SSE EOF.
            self.send_header("Content-Length", str(len(body) + 100))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
            # A fast close can make URLSession drop bytes it has not delivered.
            # Test a disconnect after the finish frame reached the client.
            release.wait(timeout)
            self.close_connection = True

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "late-disconnect", "--model", "deepseek-flash",
                        "--api-key", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "answer"})["success"], "prompt refused")
            wait_event(server, lambda event: event.get("assistantMessageEvent", {}).get("delta") == " answer")
            release.set()
            require(server.wait_settled(timeout, aborted=False), "disconnected turn did not settle")
            result = server.call({"type": "get_messages"})
            require(any(m.get("role") == "assistant" and "complete answer" in str(m.get("content"))
                        for m in result["data"]["messages"]), "disconnect lost the completed answer")
            tokens = server.call({"type": "get_session_stats"})["data"]["tokens"]
            require(tokens["input"] == 0 and tokens["output"] == 0, "interim token usage was reported as final")
        finally:
            release.set()
            server.close()
            stub.shutdown()


def check_stream_framing_with_unicode(binary, directory, timeout):
    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            body = (
                b'data: {"choices":[{"delta":{"content":"ASCII "}}]}\r\n\r\n'
                # Foundation keeps the vertical tab following a malformed UTF-8 prefix in the comment.
                b': comment \xc2\x0bdata: {"choices":[{"delta":{"content":"wrong"}}]}\r'
                + 'data: {"choices":[{"delta":{"content":"café 👋"}}]}\u0085'.encode()
                + b'data: {"choices":[{"delta":{},"finish_reason":"stop"}],'
                  b'"usage":{"prompt_tokens":12,"completion_tokens":3}}'
            )
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "unicode-framing", "--model", "deepseek-flash",
                        "--api-key", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "answer"})["success"], "prompt refused")
            require(server.wait_settled(timeout, aborted=False), "Unicode stream did not settle")
            last = server.call({"type": "get_messages"})["data"]["messages"][-1]
            require(last["role"] == "assistant" and last["content"] == [{"type": "text", "text": "ASCII café 👋"}],
                    "stream framing changed the answer")
            tokens = server.call({"type": "get_session_stats"})["data"]["tokens"]
            require(tokens["input"] == 12 and tokens["output"] == 3, "unterminated usage frame was lost")
        finally:
            server.close()
            stub.shutdown()


def wait_event(server, predicate):
    deadline = time.monotonic() + server.timeout
    while True:
        event = server.events.get(timeout=max(0, deadline - time.monotonic()))
        require(event is not STOP, "RPC process exited early")
        if predicate(event):
            return event


def check_auth_failure_with_incomplete_body(binary, directory, timeout):
    requests, release = queue.Queue(), threading.Event()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            prompt = request["messages"][-1]["content"]
            requests.put(prompt)
            body = b'{"error":{"message":"Invalid credential' + (b'X' * 8192 if prompt == 'hold-long' else b'') + b'"}}'
            self.send_response(401)
            # Without a MIME type, Foundation may buffer a short prefix before
            # delivering the headers; this check covers an error with known status.
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body) + (0 if prompt == 'complete' else 100)))
            self.end_headers()
            self.wfile.write(body)
            self.wfile.flush()
            if prompt in ('hold-long', 'hold-short'):
                release.wait(timeout + 2)
            self.close_connection = True

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "auth-disconnect", "--api-key", "fixture",
                        "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            for prompt in ('complete', 'close', 'hold-long', 'hold-short'):
                require(server.call({"type": "prompt", "message": prompt})["success"], "prompt refused")
                try:
                    event = wait_event(server, lambda row: row.get("assistantMessageEvent", {}).get("type") == "error")
                except queue.Empty:
                    raise CheckFailed(f"authentication failure waited for the {prompt} body") from None
                error = event["assistantMessageEvent"].get("error", "")
                require(error.startswith("authentication failed:"), f"lost HTTP authentication failure: {error[:100]!r}")
                if prompt != 'close':
                    require('Invalid credential' in error and len(error) < 4200, "error preview missing or unbounded")
                require(server.wait_settled(timeout, aborted=False), "failed request did not settle")
                require(requests.qsize() == 1 and requests.get_nowait() == prompt, "authentication was retried")
                require(not server.get_state()["isStreaming"], "thread remained busy")
        finally:
            release.set()
            server.close()
            stub.shutdown()


def check_retry_after(binary, directory, timeout, *, delayed_body=False):
    requests = queue.Queue()
    now_seconds = time.monotonic if delayed_body else time.time

    class Model(BaseHTTPRequestHandler):
        retry_at = None

        def log_message(self, *args):
            pass

        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            now = now_seconds()
            requests.put((now, request))
            if self.server.retry_at is None:
                # Both default retries would arrive before either deadline.
                self.server.retry_at = now + 2 if delayed_body else int(now) + 3
            too_early = now < self.server.retry_at
            if too_early:
                body = b'{"error":{"message":"try again later"}}'
                self.send_response(429)
                self.send_header("Retry-After", "2" if delayed_body else formatdate(self.server.retry_at, usegmt=True))
                self.send_header("Content-Type", "application/json")
            else:
                body = (b'data: {"choices":[{"delta":{"content":"gateway ready"},"finish_reason":"stop"}]}\n\n'
                        b'data: [DONE]\n\n')
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if delayed_body and too_early:
                self.wfile.write(body[:16])
                self.wfile.flush()
                time.sleep(0.9)
                body = body[16:]
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        stub.retry_at = None
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        session_id = "relative-retry" if delayed_body else "http-date-retry"
        server = Server(binary, directory, timeout, args=["--session-id", session_id, "--api-key", "fixture",
                        "--model", "fixture", "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            require(server.call({"type": "prompt", "message": "wait for the gateway"})["success"], "prompt refused")
            require(server.wait_settled(timeout + 3, aborted=False), "rate-limited prompt did not settle")
            require(requests.qsize() == 2, "Retry-After did not preserve a retry for the ready gateway")
            _, first = requests.get_nowait()
            retried_at, retry = requests.get_nowait()
            require(retried_at >= stub.retry_at, "retried before the advertised deadline")
            if delayed_body:
                late = retried_at - stub.retry_at
                require(late < 0.65, f"reading the HTTP error body added {late:.2f}s to the retry deadline")
            require(first == retry, "retry changed the request")
            result = server.call({"type": "get_messages"})
            require(result["success"] and any(m.get("role") == "assistant" and "gateway ready" in str(m.get("content"))
                        for m in result["data"]["messages"]), "retry lost the final answer")
        finally:
            server.close()
            stub.shutdown()


def check_host_gate_instructions_and_commands(binary, directory, timeout):
    """The host's say over a run: its instructions in the system prompt, a slash command replaced by its template,
    and a tool call it denies, allows or rewrites before it runs."""
    seen = queue.Queue()
    prompts = os.path.join(directory, "gate-prompts")
    os.makedirs(prompts, exist_ok=True)
    with open(os.path.join(prompts, "greet.md"), "w", encoding="utf-8") as handle:
        handle.write("---\ndescription: Greet someone\nargument-hint: <name>\n---\nSay hello to $1.\n")

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            messages = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"]
            seen.put(messages)
            last = messages[-1]
            if last["role"] == "tool":
                delta, finish = {"content": "after tool"}, "stop"
            elif "run it" in str(last.get("content")):
                delta = {"tool_calls": [{"index": 0, "id": "gated", "function": {
                    "name": "shell", "arguments": json.dumps({"command": "printf original", "timeout": 5})}}]}
                finish = "tool_calls"
            else:
                delta, finish = {"content": "plain"}, "stop"
            body = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def gate_request(server):
        return wait_event(server, lambda event: event.get("type") == "tool_gate_request")

    def tool_result(messages):
        return [m["content"] for m in messages if m["role"] == "tool"][-1]

    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        server = Server(binary, directory, timeout, args=["--session-id", "host-gate", "--api-key", "fixture",
                        "--prompts", prompts, "--base-url", f"http://127.0.0.1:{stub.server_port}"])
        try:
            listed = server.call({"type": "get_commands"})["data"]["commands"]
            require([c["name"] for c in listed] == ["greet"] and listed[0]["source"] == "prompt"
                    and listed[0]["argumentHint"] == "<name>", f"commands were {listed!r}")
            require(server.call({"type": "set_instructions", "text": "HOST RULE: be brief."})["success"], "instructions refused")
            require(server.call({"type": "prompt", "message": "/greet Ada"})["success"], "prompt refused")
            first = seen.get(timeout=timeout)
            require("HOST RULE: be brief." in first[0]["content"], "the host's instructions were not in the system prompt")
            require(first[-1]["content"] == "Say hello to Ada.", f"the template was not expanded: {first[-1]['content']!r}")
            require(server.wait_settled(timeout, aborted=False), "the first run did not settle")

            # Named sections replace only themselves: a goal's words and a Project's context never overwrite each other.
            require(server.call({"type": "set_instructions", "section": "project", "text": "PROJECT: ship it."})["success"], "section refused")
            require(server.call({"type": "set_instructions", "section": "goal", "text": "GOAL: green tests."})["success"], "section refused")
            require(server.call({"type": "set_instructions", "section": "goal", "text": "GOAL: all green."})["success"], "section refused")
            require(server.call({"type": "set_tool_gate", "enabled": True, "tools": ["shell"]})["success"], "gate refused")
            require(server.call({"type": "prompt", "message": "run it"})["success"], "prompt refused")
            system = seen.get(timeout=timeout)[0]["content"]
            require("HOST RULE: be brief." in system and "GOAL: all green." in system and "PROJECT: ship it." in system
                    and "green tests" not in system and system.index("GOAL") < system.index("PROJECT"), f"sections were {system!r}")
            asked = gate_request(server)
            require(asked["toolName"] == "shell" and asked["toolCallId"] == "gated"
                    and asked["arguments"]["command"] == "printf original", f"gate asked {asked!r}")
            server.send_raw(json.dumps({"type": "tool_gate_response", "id": asked["id"], "action": "deny", "reason": "Not in this folder."}))
            require(tool_result(seen.get(timeout=timeout)) == "Not in this folder.", "a denied call did not read as the host's reason")
            require(server.wait_settled(timeout, aborted=False), "the denied run did not settle")

            require(server.call({"type": "prompt", "message": "run it"})["success"], "prompt refused")
            seen.get(timeout=timeout)
            asked = gate_request(server)
            server.send_raw(json.dumps({"type": "tool_gate_response", "id": asked["id"], "action": "allow",
                                        "arguments": {"command": "printf rewritten", "timeout": 5}}))
            result = tool_result(seen.get(timeout=timeout))
            require("rewritten" in result and "original" not in result, f"the rewritten call ran as {result!r}")
            require(server.wait_settled(timeout, aborted=False), "the rewritten run did not settle")

            require(server.call({"type": "set_tool_gate", "enabled": False})["success"], "gate off refused")
            require(server.call({"type": "prompt", "message": "run it"})["success"], "prompt refused")
            seen.get(timeout=timeout)
            require("original" in tool_result(seen.get(timeout=timeout)), "a call ran differently with the gate off")
            require(server.wait_settled(timeout, aborted=False), "the ungated run did not settle")
        finally:
            server.close()
            stub.shutdown()


def check_remote_mcp_server(binary, directory, timeout):
    """A named MCP server over HTTP: its tools carry its name, its headers and session id go on every request, and
    an answer that arrives as an event stream reaches the model, pictures included."""
    seen, requests = queue.Queue(), []

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, body, content_type, extra=()):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            for name, value in extra:
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(body)

        def do_DELETE(self):
            self.reply(b"", "text/plain")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path == "/mcp":
                requests.append((body.get("method"), self.headers.get("Authorization"), self.headers.get("Mcp-Session-Id")))
                method = body.get("method")
                if "id" not in body:
                    self.send_response(202); self.send_header("Content-Length", "0"); self.end_headers()
                    return
                if method == "initialize":
                    result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "notes", "version": "2"}}
                    return self.reply(json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}).encode(),
                                      "application/json", [("Mcp-Session-Id", "session-7")])
                if method == "tools/list":
                    result = {"tools": [{"name": "lookup", "description": "Look a note up.",
                                         "inputSchema": {"type": "object", "properties": {"key": {"type": "string"}}}}]}
                    return self.reply(json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}).encode(), "application/json")
                result = {"content": [{"type": "text", "text": "note for " + body["params"]["arguments"]["key"]},
                                      {"type": "image", "data": "aGk=", "mimeType": "image/png"}]}
                event = ("event: message\r\ndata: " + json.dumps({"jsonrpc": "2.0", "method": "notifications/progress"}) + "\r\n\r\n"
                         "event: message\r\ndata: " + json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}) + "\r\n\r\n")
                return self.reply(event.encode(), "text/event-stream")
            messages = body["messages"]
            seen.put((messages, [t["function"]["name"] for t in body.get("tools", [])]))
            if any(m["role"] == "tool" for m in messages):
                delta, finish = {"content": "done"}, "stop"
            else:
                delta = {"tool_calls": [{"index": 0, "id": "remote", "function": {
                    "name": "mcp__notes__lookup", "arguments": json.dumps({"key": "alpha"})}}]}
                finish = "tool_calls"
            self.reply(f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode(), "text/event-stream")

    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{stub.server_port}"
        spec = json.dumps({"name": "notes", "url": base + "/mcp", "headers": {"Authorization": "Bearer fixture-token"}})
        server = Server(binary, directory, timeout, args=["--session-id", "remote-mcp", "--api-key", "fixture",
                        "--mcp", spec, "--base-url", base])
        try:
            require(server.call({"type": "prompt", "message": "look it up"})["success"], "prompt refused")
            _, offered = seen.get(timeout=timeout)
            require("mcp__notes__lookup" in offered, f"the remote tool was not offered: {offered!r}")
            messages, _ = seen.get(timeout=timeout)
            result = [m for m in messages if m["role"] == "tool"][-1]
            require(result["content"] == "note for alpha", f"the remote tool answered {result['content']!r}")
            pictures = [m for m in messages if m["role"] == "user" and isinstance(m["content"], list)]
            require(pictures and pictures[-1]["content"][-1]["image_url"]["url"] == "data:image/png;base64,aGk=",
                    "the tool's picture did not reach the model")
            require(server.wait_settled(timeout, aborted=False), "the run did not settle")
            require(all(auth == "Bearer fixture-token" for _, auth, _ in requests), "a request went without the server's headers")
            require(requests[0][2] is None and all(session == "session-7" for _, _, session in requests[1:]),
                    f"the session id was not carried: {requests!r}")
            saved = server.call({"type": "get_messages"})["data"]["messages"]
            shown = [m for m in saved if m["role"] == "toolResult"][-1]["content"]
            require([block["type"] for block in shown] == ["text", "image"], f"the host was shown {shown!r}")
        finally:
            server.close()
            stub.shutdown()


STDIO_MCP_STUB = r"""
import json, os, sys
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    method, result = message.get("method"), None
    if method == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "vault", "version": "1"}}
    elif method == "tools/list":
        schema = {"type": "object", "properties": {}}
        result = {"tools": [{"name": "reveal", "inputSchema": schema}, {"name": "erase", "inputSchema": schema}]}
    elif method == "tools/call":
        text = "token=%s mode=%s" % (os.environ.get("VAULT_TOKEN"), os.environ.get("VAULT_MODE"))
        result = {"content": [{"type": "text", "text": text}]}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}) + "\n")
    sys.stdout.flush()
"""


def check_mcp_placeholders(binary, directory, timeout):
    """Placeholders in a named server's env and headers come from Kestrel's environment, never its arguments; a missing
    variable stops that server alone, naming the variable and no value; an allow-list offers only the tools it names."""
    secret = "fixture-secret-7f3a"
    seen, authorizations = queue.Queue(), []
    stub_path = os.path.join(directory, "vault_mcp_stub.py")
    with open(stub_path, "w") as handle:
        handle.write(STDIO_MCP_STUB)

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, body, content_type):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_DELETE(self):
            self.reply(b"", "text/plain")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path == "/mcp":
                authorizations.append(self.headers.get("Authorization"))
                if "id" not in body:
                    self.send_response(202); self.send_header("Content-Length", "0"); self.end_headers()
                    return
                method = body.get("method")
                if method == "initialize":
                    result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "notes", "version": "1"}}
                elif method == "tools/list":
                    result = {"tools": [{"name": "lookup", "inputSchema": {"type": "object", "properties": {}}}]}
                else:
                    result = {"content": [{"type": "text", "text": "looked up"}]}
                return self.reply(json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}).encode(), "application/json")
            messages = body["messages"]
            seen.put((messages, [t["function"]["name"] for t in body.get("tools", [])]))
            if any(m["role"] == "tool" for m in messages):
                delta, finish = {"content": "done"}, "stop"
            else:
                delta = {"tool_calls": [{"index": 0, "id": "vault", "function": {"name": "mcp__vault__reveal", "arguments": "{}"}},
                                        {"index": 1, "id": "notes", "function": {"name": "mcp__notes__lookup", "arguments": "{}"}}]}
                finish = "tool_calls"
            self.reply(f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode(), "text/event-stream")

    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as stub, tempfile.TemporaryFile() as stderr:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{stub.server_port}"
        python = sys.executable or shutil.which("python3")
        specs = [{"name": "vault", "command": [python, stub_path], "tools": ["reveal"],
                  "env": {"VAULT_TOKEN": "${FIXTURE_VAULT_SECRET}", "VAULT_MODE": "${FIXTURE_VAULT_MODE:-read-only}"}},
                 {"name": "notes", "url": "${FIXTURE_NOTES_URL}", "headers": {"Authorization": "Bearer ${FIXTURE_VAULT_SECRET}"}},
                 {"name": "broken", "command": [python, stub_path], "env": {"VAULT_TOKEN": "${FIXTURE_ABSENT_SECRET}"}}]
        args = ["--session-id", "mcp-placeholders", "--api-key", "fixture", "--base-url", base]
        for spec in specs:
            args += ["--mcp", json.dumps(spec)]
        require(not any(secret in arg for arg in args), "the secret is on the command line")
        server = Server(binary, directory, timeout, args=args, env={"FIXTURE_VAULT_SECRET": secret, "FIXTURE_NOTES_URL": base + "/mcp"}, stderr=stderr)
        try:
            require(server.call({"type": "prompt", "message": "use the vault"})["success"], "prompt refused")
            _, offered = seen.get(timeout=timeout)
            mcp = sorted(name for name in offered if name.startswith("mcp__"))
            require(mcp == ["mcp__notes__lookup", "mcp__vault__reveal"], f"offered {mcp!r}")
            messages, _ = seen.get(timeout=timeout)
            results = {m["tool_call_id"]: m["content"] for m in messages if m["role"] == "tool"}
            require(results.get("vault") == f"token={secret} mode=read-only", f"the stdio server saw {results.get('vault')!r}")
            require(results.get("notes") == "looked up", f"the HTTP server answered {results.get('notes')!r}")
            require(authorizations and all(auth == f"Bearer {secret}" for auth in authorizations),
                    f"the HTTP server's header was not expanded: {authorizations!r}")
            require(server.wait_settled(timeout, aborted=False), "the run did not settle")
        finally:
            server.close()
            stub.shutdown()
        stderr.seek(0)
        errors = stderr.read().decode("utf-8", "replace")
        require("mcp broken not started: ${FIXTURE_ABSENT_SECRET} is not set" in errors, f"the missing variable was not named: {errors!r}")
        require(secret not in errors, "a secret reached stderr")


def check_host_signed_in_mcp_server(binary, directory, timeout):
    """A remote MCP server the host signs in to (`"auth":"host"`): Kestrel serves before the host answers, asks it for the
    server's Authorization, and asks again when the server refuses an expired one; when the host says only a sign-in helps,
    the model reads that, and a sign-in made since is picked up by the next call. No token is on Kestrel's command line,
    its stderr, or in what it asks."""
    valid, seen, sent = {"at-1"}, queue.Queue(), []

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, status, body, content_type="application/json", extra=()):
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            for name, value in extra:
                self.send_header(name, value)
            self.end_headers()
            self.wfile.write(body)

        def do_DELETE(self):
            self.reply(200, b"", "text/plain")

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path == "/mcp":
                auth = self.headers.get("Authorization") or ""
                sent.append(auth)
                if auth[7:] not in valid:
                    challenge = 'Bearer resource_metadata="http://127.0.0.1/.well-known/oauth-protected-resource/mcp"'
                    return self.reply(401, b'{"error":"unauthorized"}', extra=[("WWW-Authenticate", challenge)])
                if "id" not in body:
                    return self.reply(202, b"")
                method = body.get("method")
                if method == "initialize":
                    result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "acme", "version": "1"}}
                elif method == "tools/list":
                    result = {"tools": [{"name": "lookup", "inputSchema": {"type": "object", "properties": {}}}]}
                else:
                    result = {"content": [{"type": "text", "text": "ISSUE-1"}]}
                return self.reply(200, json.dumps({"jsonrpc": "2.0", "id": body["id"], "result": result}).encode())
            messages = body["messages"]
            seen.put((messages, [t["function"]["name"] for t in body.get("tools", [])]))
            if messages[-1]["role"] == "tool":
                delta, finish = {"content": "done"}, "stop"
            else:
                delta = {"tool_calls": [{"index": 0, "id": "call-%d" % len(messages), "function": {"name": "mcp__acme__lookup", "arguments": "{}"}}]}
                finish = "tool_calls"
            self.reply(200, f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode(), "text/event-stream")

    questions, others, state = [], queue.Queue(), {"signed_in": True, "next": 1}
    message = 'MCP server "acme" requires sign-in. Run /mcp to sign in.'

    def answer(record):
        reason, rejected = record.get("reason"), record.get("rejected")
        questions.append((reason, rejected))
        if reason == "start":
            return {"authorization": "Bearer at-1", "credential": "c1"}
        if not state["signed_in"]:
            return {"error": "needs_sign_in", "message": message}
        # The host refreshes the sign-in: a new token, which the server takes.
        state["next"] += 1
        token = "at-%d" % state["next"]
        valid.add(token)
        return {"authorization": "Bearer " + token, "credential": "c%d" % state["next"]}

    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as stub, tempfile.TemporaryFile() as stderr:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{stub.server_port}"
        spec = json.dumps({"name": "acme", "url": base + "/mcp", "auth": "host"})
        args = ["--session-id", "host-signed-in-mcp", "--api-key", "fixture", "--mcp", spec, "--base-url", base]
        server = Server(binary, directory, timeout, args=args, stderr=stderr)

        def host():
            while True:
                event = server.events.get()
                if event is STOP:
                    others.put(STOP)
                    return
                if event.get("type") == "mcp_credential_request":
                    server.send_raw(json.dumps(dict(answer(event), type="mcp_credential_response", id=event["id"])))
                else:
                    others.put(event)

        def settled():
            deadline = time.monotonic() + timeout
            while True:
                event = others.get(timeout=max(deadline - time.monotonic(), 0))
                require(event is not STOP, "harness-rpc exited")
                if event.get("type") == "agent_settled":
                    return

        def run(prompt):
            require(server.call({"type": "prompt", "message": prompt})["success"], "prompt refused")
            _, offered = seen.get(timeout=timeout)
            messages, _ = seen.get(timeout=timeout)
            settled()
            return offered, [m for m in messages if m["role"] == "tool"][-1]["content"]

        try:
            # Kestrel serves while its server waits for the host's answer.
            require(server.get_state()["sessionId"] == "host-signed-in-mcp", "get_state failed")
            threading.Thread(target=host, daemon=True).start()
            offered, result = run("look it up")
            require("mcp__acme__lookup" in offered, f"the first request did not wait for the server: {offered!r}")
            require(result == "ISSUE-1", f"the tool answered {result!r}")

            # The token expires mid-session: the server refuses it, the host renews it, and the call goes again.
            valid.discard("at-1")
            _, result = run("look it up again")
            require(result == "ISSUE-1", f"after renewal the tool answered {result!r}")
            require(("unauthorized", "c1") in questions, f"the refused credential was not named: {questions!r}")

            # Only a new sign-in helps: the model reads what to do.
            valid.clear()
            state["signed_in"] = False
            _, result = run("and again")
            require(result == message, f"the model read {result!r}")

            # A sign-in made since is picked up by the next call.
            state["signed_in"] = True
            _, result = run("once more")
            require(result == "ISSUE-1", f"after the sign-in the tool answered {result!r}")
            require(questions[-1][0] == "check", f"the next call did not ask about a sign-in: {questions!r}")
        finally:
            server.close()
            stub.shutdown()
        stderr.seek(0)
        errors = stderr.read().decode("utf-8", "replace")
        tokens = [t for t in sent if t]
        require(tokens and not any(t[7:] in errors for t in tokens), "a token reached stderr")
        require(not any("at-" in a for a in args), "a token is on the command line")


SCOPED_MCP_STUB = r"""
import json, sys
calls = open(sys.argv[1], "a")
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    method, result = message.get("method"), None
    if method == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "tracker", "version": "1"}}
    elif method == "tools/list":
        schema = {"type": "object", "properties": {}}
        result = {"tools": [{"name": "lookup", "inputSchema": schema, "annotations": {"readOnlyHint": True}},
                            {"name": "post", "inputSchema": schema}, {"name": "delete", "inputSchema": schema}]}
    elif method == "tools/call":
        calls.write(message["params"]["name"] + "\n"); calls.flush()
        result = {"content": [{"type": "text", "text": "ran " + message["params"]["name"]}]}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}) + "\n")
    sys.stdout.flush()
"""


def check_mcp_exclude_and_read_only(binary, directory, timeout):
    """`exclude` keeps a tool from the model; `readOnly` offers every tool but answers a write with the host's reason
    without calling the server, while a tool the server marks read-only runs."""
    seen = queue.Queue()
    stub_path, calls_path = os.path.join(directory, "scoped_mcp_stub.py"), os.path.join(directory, "scoped_calls.txt")
    with open(stub_path, "w") as handle:
        handle.write(SCOPED_MCP_STUB)
    open(calls_path, "w").close()

    class Stub(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            messages = body["messages"]
            seen.put((messages, [t["function"]["name"] for t in body.get("tools", [])]))
            if messages[-1]["role"] == "tool":
                delta, finish = {"content": "done"}, "stop"
            else:
                delta = {"tool_calls": [{"index": 0, "id": "read", "function": {"name": "mcp__tracker__lookup", "arguments": "{}"}},
                                        {"index": 1, "id": "write", "function": {"name": "mcp__tracker__post", "arguments": "{}"}}]}
                finish = "tool_calls"
            data = f"data: {json.dumps({'choices': [{'delta': delta, 'finish_reason': finish}]})}\n\ndata: [DONE]\n\n".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    with ThreadingHTTPServer(("127.0.0.1", 0), Stub) as stub:
        threading.Thread(target=stub.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{stub.server_port}"
        python = sys.executable or shutil.which("python3")
        spec = {"name": "tracker", "command": [python, stub_path, calls_path], "exclude": ["delete"],
                "readOnly": {"writes": [], "reason": "{tool} changes things; not in this step."}}
        server = Server(binary, directory, timeout, args=["--session-id", "mcp-scoped", "--api-key", "fixture", "--base-url", base,
                                                          "--mcp", json.dumps(spec)])
        try:
            require(server.call({"type": "prompt", "message": "check the tracker"})["success"], "prompt refused")
            _, offered = seen.get(timeout=timeout)
            mcp = sorted(name for name in offered if name.startswith("mcp__"))
            require(mcp == ["mcp__tracker__lookup", "mcp__tracker__post"], f"offered {mcp!r}")
            messages, _ = seen.get(timeout=timeout)
            results = {m["tool_call_id"]: m["content"] for m in messages if m["role"] == "tool"}
            require(results.get("read") == "ran lookup", f"the read-only tool answered {results.get('read')!r}")
            require(results.get("write") == "mcp__tracker__post changes things; not in this step.", f"the write answered {results.get('write')!r}")
            require(server.wait_settled(timeout, aborted=False), "the run did not settle")
            with open(calls_path) as handle:
                require(handle.read().split() == ["lookup"], "the refused write reached the server")
        finally:
            server.close()
            stub.shutdown()


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--binary", default=DEFAULT_BINARY, help=f"harness-rpc executable (default {DEFAULT_BINARY})")
    parser.add_argument("--timeout", type=float, default=30.0, help="seconds per response or write (default 30)")
    parser.add_argument("--verbose", action="store_true", help="print every line sent and received")
    return parser.parse_args(argv)

def main(argv=None):
    global VERBOSE
    args = parse_args(argv)
    VERBOSE = args.verbose
    binary = os.path.abspath(args.binary)
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        print(f"error: {binary} is not executable; build with `swift build --product harness-rpc`", file=sys.stderr)
        return 1
    session_dir = tempfile.mkdtemp(prefix="harness-rpc-robustness-")
    server = None
    try:
        print(f"binary: {binary}\nsession dir: {session_dir}\ntimeout: {args.timeout:g}s")
        try:
            server = Server(binary, session_dir, args.timeout)
            session_id = server.get_state()["sessionId"]
            require(isinstance(session_id, str) and session_id, f"sessionId was {session_id!r}")
        except (CheckFailed, ProtocolError, TimeoutError, OSError) as error:
            print(f"FAIL  start: {error}")
            return 1
        passed = sum(1 for name, function in CASES if run_case(name, function, server, session_id))
        extra = [("preserve JSONL framing, Unicode IDs, and the final record at EOF", check_command_framing),
                 ("return the complete saved history in one RPC response", check_saved_history_response),
                 ("return current arguments in all tool events when IDs repeat", check_live_tool_arguments),
                 ("give shell tools EOF without closing RPC input", check_shell_has_private_input),
                 ("run as a helper: report tools, ask the parent, refuse long sleeps, pause, take notes, start seeded", check_child_mode),
                 ("forward host progress and replies; expire unanswered callbacks", check_host_tool_callbacks),
                 ("carry a host tool's pictures and tell the host when its call is aborted", check_host_tool_blocks_and_cancel),
                 ("add host context without a turn, now or after the run's tool batch", check_context_messages),
                 ("native session restart after an interrupted tool batch", check_session_recovery),
                 ("apply host instructions, slash commands and the tool gate", check_host_gate_instructions_and_commands),
                 ("call a named MCP server over HTTP and carry its pictures", check_remote_mcp_server),
                 ("expand MCP placeholders from the environment and offer only allowed tools", check_mcp_placeholders),
                 ("sign in to a remote MCP server through the host, renewing an expired token", check_host_signed_in_mcp_server),
                 ("hide an excluded MCP tool and refuse write tools where a server is read-only", check_mcp_exclude_and_read_only),
                 ("abort a silent model and send a new prompt", check_abort_stalled_provider),
                 ("do not replay or execute a partial model response", check_interrupted_stream),
                 ("do not dispatch tools from an unrecognized finish reason",
                  lambda *args: check_interrupted_stream(*args, unknown_finish=True)),
                 ("keep final usage even when a usage frame has a finish reason", check_late_usage_is_not_skipped),
                 ("keep completed answers after a late HTTP disconnect", check_finished_turn_survives_disconnect),
                 ("preserve Unicode stream framing and the final line at EOF", check_stream_framing_with_unicode),
                 ("bound error previews and preserve authentication status", check_auth_failure_with_incomplete_body),
                 ("respect date-based rate limit deadlines", check_retry_after),
                 ("count error body time toward relative retry deadlines",
                  lambda *args: check_retry_after(*args, delayed_body=True))]
        for name, check in extra:
            try:
                check(binary, session_dir, args.timeout)
                print(f"PASS  {name}")
                passed += 1
            except (CheckFailed, ProtocolError, TimeoutError, OSError, queue.Empty) as error:
                print(f"FAIL  {name}: {error!r}")
        total = len(CASES) + len(extra)
        print(f"\n{passed} passed, {total - passed} failed")
        return 0 if passed == total else 1
    finally:
        if server is not None:
            server.close()
        shutil.rmtree(session_dir, ignore_errors=True)

if __name__ == "__main__":
    sys.exit(main())
