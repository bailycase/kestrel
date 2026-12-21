"""Hand-off over the RPC wire, with no key: a scripted OpenAI-compatible provider on the loopback.

A conversation another harness had is seeded into a new session (`--seed-history`) and continued without a new message
(`get_restart_recovery`, `resume_session`); a run is held at its next boundary (`hold_at_boundary`) and let go.

    python3 scripts/rpc-handoff.py [.build/debug/harness-rpc]
"""
import http.server, json, os, queue, subprocess, sys, tempfile, threading, uuid

binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".build/debug/harness-rpc")
requests = []


class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        requests.append(body)
        last = body["messages"][-1]
        users = [m for m in body["messages"] if m["role"] == "user"]
        said = users[-1]["content"] if users else ""
        said = said if isinstance(said, str) else " ".join(p.get("text", "") for p in said)
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish=None):
            choice = {"index": 0, "delta": delta, "finish_reason": finish}
            self.wfile.write(("data: " + json.dumps({"choices": [choice]}) + "\n\n").encode())

        if last["role"] == "tool":
            chunk({"content": "continued after " + last["content"].strip()})
            chunk({}, "stop")
        elif said.startswith("tool"):
            chunk({"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                                   "function": {"name": "shell", "arguments": json.dumps({"command": "echo hi"})}}]})
            chunk({}, "tool_calls")
        else:
            chunk({"content": "ok"})
            chunk({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_address[1]}/v1"

failed = total = 0


def check(label, condition, detail=""):
    global failed, total
    total += 1
    print(("PASS  " if condition else "FAIL  ") + label + ("" if condition else f": {detail}"))
    if not condition:
        failed += 1


def start(work, session, extra=()):
    proc = subprocess.Popen([binary, "--base-url", base, "--api-key", "fixture", "--model", "fixture", "--session-dir", work,
                             "--session-id", session, "--cwd", work, *extra],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    lines = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l) for l in proc.stdout], daemon=True).start()

    def send(o):
        proc.stdin.write(json.dumps(o) + "\n")
        proc.stdin.flush()

    def get(t=30):
        try:
            return json.loads(lines.get(timeout=t))
        except queue.Empty:
            raise SystemExit("timed out")

    def ask(o):
        send(o)
        while True:
            rec = get()
            if rec.get("type") == "response" and rec.get("id") == o["id"]:
                return rec

    return proc, send, get, ask


def until(get, kind):
    seen = []
    while True:
        rec = get()
        seen.append(rec)
        if rec.get("type") == kind:
            return seen


work = tempfile.mkdtemp()

# 1. Another harness's conversation, stopped after a tool's result, continues here without a new message.
seed = os.path.join(work, "seed.json")
with open(seed, "w") as f:
    json.dump({"version": 1, "messages": [
        {"role": "user", "content": "list the files", "timestamp": 1000},
        {"role": "assistant", "stopReason": "toolUse", "timestamp": 1001, "provider": "anthropic", "model": "claude",
         "content": [{"type": "thinking", "thinking": "look", "thinkingSignature": "sealed"},
                     {"type": "toolCall", "id": "call_x|fc_1", "name": "shell", "arguments": {"command": "ls"}}]},
        {"role": "toolResult", "toolCallId": "call_x|fc_1", "toolName": "shell", "isError": False, "timestamp": 1002,
         "content": [{"type": "text", "text": "a.txt"}]},
    ]}, f)
proc, send, get, ask = start(work, "seeded", ["--seed-history", seed])
messages = ask({"id": "m", "type": "get_messages"})["data"]["messages"]
check("the seed is the thread's history", [m["role"] for m in messages] == ["user", "assistant", "toolResult"], str(messages))
check("another provider's seal is left out", "sealed" not in json.dumps(messages))
recovery = ask({"id": "r", "type": "get_restart_recovery"})["data"]
token = (recovery.get("checkpoint") or {}).get("token")
check("an unfinished turn offers a checkpoint", token is not None and len(token) == 64, str(recovery))
operation = str(uuid.uuid4())
resumed = ask({"id": "s", "type": "resume_session", "token": token, "operationID": operation})
check("resume is accepted", resumed.get("success") and resumed["data"]["state"] == "accepted", str(resumed))
seen = until(get, "agent_settled")
replies = [r["message"] for r in seen if r.get("type") == "message_end" and r["message"]["role"] == "assistant"]
check("the run continues from the tool's result", replies and "continued after a.txt" in json.dumps(replies), str(replies))
check("nothing is said in the user's name", not any(r.get("type") == "message_end" and r["message"]["role"] == "user" for r in seen))
receipt = ask({"id": "o", "type": "get_recovery_operation", "operationID": operation})["data"]["receipt"]
check("the operation settled", receipt and receipt["state"] == "settled", str(receipt))
again = ask({"id": "a", "type": "resume_session", "token": token, "operationID": operation})
check("the same operation answers what it did", again.get("success") and again["data"]["operationID"] == operation, str(again))
done = ask({"id": "d", "type": "get_restart_recovery"})["data"]
check("a finished turn has nothing to continue", done.get("refusal") == "recovery_completed", str(done))
proc.stdin.close()
proc.wait(timeout=10)

# The same seed again adds nothing.
proc, send, get, ask = start(work, "seeded", ["--seed-history", seed])
messages = ask({"id": "m", "type": "get_messages"})["data"]["messages"]
check("a seed given twice adds nothing", [m["role"] for m in messages] == ["user", "assistant", "toolResult", "assistant"], str(messages))
proc.stdin.close()
proc.wait(timeout=10)

# 2. A run held at its next boundary asks the model nothing until it is let go.
proc, send, get, ask = start(work, "held")
check("hold accepted", ask({"id": "h", "type": "hold_at_boundary", "enabled": True}).get("success"))
before = len(requests)
send({"id": "p", "type": "prompt", "message": "tool please"})
seen = until(get, "boundary_held")
# The first boundary comes before the first request; let that one go and hold the next, after the tool's result.
check("the first hold comes before any request", len(requests) == before, str(len(requests) - before))
ask({"id": "g", "type": "hold_at_boundary", "enabled": False})
ask({"id": "h2", "type": "hold_at_boundary", "enabled": True})
seen = until(get, "boundary_held")
check("the second hold comes after the tool's result", any(r.get("type") == "tool_execution_end" for r in seen), str([r.get("type") for r in seen]))
held = len(requests)
state = ask({"id": "st", "type": "get_state"})["data"]
check("a held run is still running", state["isStreaming"] is True, str(state))
ask({"id": "g2", "type": "hold_at_boundary", "enabled": False})
seen = until(get, "agent_settled")
check("let go, it asks the model again", len(requests) == held + 1, str(len(requests) - held))
proc.stdin.close()
proc.wait(timeout=10)

print(f"{total - failed}/{total} passed")
sys.exit(1 if failed else 0)
