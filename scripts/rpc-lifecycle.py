"""Drives the engine the way a host would: register a tool, abort while it is
pending, then drop the connection with a call still waiting. Both must settle
promptly instead of hanging until the timeout."""

import json, os, queue, subprocess, sys, tempfile, threading, time

ENGINE = os.path.abspath(".build/debug/harness-rpc")
failed = 0
total = 0


def check(label, condition, detail=""):
    global failed, total
    total += 1
    print(("PASS  " if condition else "FAIL  ") + label + ("" if condition else f": {detail}"))
    if not condition:
        failed += 1


class Host:
    def __init__(self, session_id, extra=None, work=None):
        work = work or tempfile.mkdtemp()
        self.proc = subprocess.Popen(
            [ENGINE, "--model", "deepseek-flash", "--session-dir", work,
             "--session-id", session_id, "--cwd", work] + (extra or []),
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1)
        self.lines = queue.Queue()
        threading.Thread(target=lambda: [self.lines.put(l) for l in self.proc.stdout], daemon=True).start()

    def send(self, record):
        self.proc.stdin.write(json.dumps(record) + "\n")
        self.proc.stdin.flush()

    def get(self, timeout=60):
        return json.loads(self.lines.get(timeout=timeout))

    def close(self):
        self.proc.stdin.close()
        self.proc.wait(timeout=10)


def register(host, name):
    host.send({"id": "r", "type": "register_tools", "tools": [{
        "name": name, "description": "Handled by the host",
        "parameters": {"type": "object", "properties": {"text": {"type": "string"}}}}]})
    while True:
        record = host.get()
        if record.get("type") == "response" and record.get("id") == "r":
            return record.get("success") is True


def case_abort_while_host_tool_waits():
    host = Host("abort-tool")
    check("registered the host tool", register(host, "host_slow"))
    host.send({"id": "p", "type": "prompt",
               "message": "Call host_slow with text x, then say done."})
    started = time.monotonic()
    requested = False
    settled = False
    tool_error = False
    request_id = None
    for _ in range(300):
        try:
            record = host.get(timeout=20)
        except queue.Empty:
            break
        if record.get("type") == "tool_request":
            requested = True
            request_id = record.get("id")
            host.send({"id": "a", "type": "abort"})
        if record.get("type") == "tool_execution_end":
            tool_error = record.get("isError") is True
        if record.get("type") == "agent_settled":
            settled = True
            break
    elapsed = time.monotonic() - started
    check("the model called the host tool", requested)
    check("abort settled the run without waiting for the host", settled, f"{elapsed:.1f}s")
    check("the pending call came back as an error", tool_error)
    check("it settled quickly", elapsed < 15, f"{elapsed:.1f}s")
    host.send({"id": "m", "type": "get_messages"})
    messages = []
    while True:
        record = host.get()
        if record.get("type") == "response" and record.get("id") == "m":
            messages = (record.get("data") or {}).get("messages") or []
            break
    paired = [m for m in messages if m.get("role") == "toolResult" and m.get("toolName") == "host_slow"]
    check("the aborted call still has a tool result", len(paired) == 1, str(len(paired)))

    # A host that answers after the abort must not add a second result or crash.
    if request_id:
        host.send({"id": "late", "type": "tool_response", "id": request_id,
                   "content": "too late", "isError": False})
    host.send({"id": "state", "type": "get_state"})
    alive = False
    while True:
        record = host.get()
        if record.get("type") == "response" and record.get("id") == "state":
            alive = record.get("success") is True
            break
    host.send({"id": "m2", "type": "get_messages"})
    while True:
        record = host.get()
        if record.get("type") == "response" and record.get("id") == "m2":
            after = (record.get("data") or {}).get("messages") or []
            break
    late_results = [m for m in after if m.get("role") == "toolResult" and m.get("toolName") == "host_slow"]
    check("a late answer is ignored", alive and len(late_results) == 1, str(len(late_results)))
    host.close()


def case_disconnect_with_pending_call():
    host = Host("disconnect")
    check("registered the host tool again", register(host, "host_slow"))
    host.send({"id": "p", "type": "prompt",
               "message": "Call host_slow with text x, then say done."})
    for _ in range(200):
        record = host.get(timeout=20)
        if record.get("type") == "tool_request":
            break
    host.proc.stdin.close()
    try:
        code = host.proc.wait(timeout=10)
        exited = True
    except subprocess.TimeoutExpired:
        host.proc.kill()
        code, exited = None, False
    check("the engine exits when the host disconnects", exited, "still running after 10s")
    check("it exits without a crash signal", exited and code >= 0, str(code))


def case_host_tool_timeout():
    host = Host("timeout", extra=["--host-tool-timeout", "1"])
    check("registered for the timeout case", register(host, "host_slow"))
    host.send({"id": "p", "type": "prompt",
               "message": "Call host_slow with text x, then say done."})
    started = time.monotonic()
    timed_out = False
    settled = False
    while time.monotonic() - started < 30:
        try:
            record = host.get(timeout=5)
        except queue.Empty:
            if host.proc.poll() is not None:
                break
            continue
        if record.get("type") == "tool_execution_end" and record.get("isError") is True:
            result = "".join(b.get("text", "") for b in ((record.get("result") or {}).get("content") or []))
            timed_out = "did not answer" in result
        if record.get("type") == "agent_settled":
            settled = True
            break
    elapsed = time.monotonic() - started
    check("an unanswered host tool times out", timed_out)
    check("the run settles after the timeout", settled)
    check("it does not wait the default two minutes", elapsed < 15, f"{elapsed:.1f}s")
    host.close()


def case_compaction_survives_a_restart():
    work = tempfile.mkdtemp()
    host = Host("compact", extra=["--compact-after", "100"], work=work)
    host.send({"id": "p", "type": "prompt",
               "message": "Do one at a time: write a.txt with 1, then read a.txt, then write b.txt with 2. Then say done."})
    started = time.monotonic()
    compactions = 0
    settled = False
    while time.monotonic() - started < 90:
        record = host.get(timeout=10)
        if record.get("type") == "compaction_start":
            compactions += 1
        if record.get("type") == "agent_settled":
            settled = True
            break
    host.close()
    check("the tool loop compacted", compactions >= 1, str(compactions))
    check("the run settled", settled)

    resumed = Host("compact", extra=["--compact-after", "100"], work=work)
    resumed.send({"id": "m", "type": "get_messages"})
    first = ""
    while True:
        record = resumed.get(timeout=20)
        if record.get("type") == "response" and record.get("id") == "m":
            messages = (record.get("data") or {}).get("messages") or []
            if messages:
                first = "".join(b.get("text", "") for b in (messages[0].get("content") or []))
            break
    resumed.close()
    check("a restart resumes from the summary",
          first.startswith("[Summary of the earlier conversation]"), first[:60])


def case_mcp_tool_collision():
    fixture = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "..", "Tests", "AgentCoreTests", "Fixtures", "mcp_collision_server.py")
    host = Host("mcp-collision", extra=["--mcp", f"python3 {os.path.abspath(fixture)}"])
    time.sleep(2)
    host.send({"id": "state", "type": "get_state"})
    alive = False
    while True:
        record = host.get()
        if record.get("type") == "response" and record.get("id") == "state":
            alive = record.get("success") is True
            break
    host.proc.stdin.close()
    host.proc.wait(timeout=10)
    stderr = host.proc.stderr.read()
    check("the engine survives a colliding MCP tool", alive)
    check("the collision is reported", "skipped duplicates: read" in stderr, stderr.strip())


def main():
    case_abort_while_host_tool_waits()
    case_disconnect_with_pending_call()
    case_host_tool_timeout()
    case_mcp_tool_collision()
    case_compaction_survives_a_restart()
    print(f"\n{total - failed} passed, {failed} failed")
    return 1 if failed else 0


raise SystemExit(main())
