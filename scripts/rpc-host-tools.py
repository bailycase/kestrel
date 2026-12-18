import json, os, subprocess, threading, queue, tempfile
work = tempfile.mkdtemp()
proc = subprocess.Popen([os.path.abspath(".build/debug/harness-rpc"),
    "--model", "deepseek-flash", "--session-dir", work, "--session-id", "hosttool", "--cwd", work],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
lines = queue.Queue()
threading.Thread(target=lambda: [lines.put(l) for l in proc.stdout], daemon=True).start()
def send(o):
    proc.stdin.write(json.dumps(o) + "\n"); proc.stdin.flush()
def get(t=180):
    try: return json.loads(lines.get(timeout=t))
    except queue.Empty: raise SystemExit("timed out")

failed = 0
total = 0
def check(label, condition, detail=""):
    global failed, total
    total += 1
    print(("PASS  " if condition else "FAIL  ") + label + ("" if condition else f": {detail}"))
    if not condition:
        failed += 1

send({"id":"r","type":"register_tools","tools":[{
    "name":"host_echo","description":"Echo text back from the host",
    "parameters":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}]})
while True:
    rec = get()
    if rec.get("type") == "response" and rec.get("id") == "r":
        check("register_tools accepted", rec.get("data", {}).get("registered") == 1, str(rec))
        break

send({"id":"p","type":"prompt","message":"Use the host_echo tool with text hello-from-host, then tell me exactly what it returned."})
answered = None
order = []
for _ in range(300):
    rec = get()
    if rec.get("type") == "tool_request":
        check("tool_request names the registered tool",
              rec.get("toolName") == "host_echo" and rec.get("arguments", {}).get("text") == "hello-from-host",
              str(rec))
        send({"id":"c","type":"tool_output","id":rec.get("id"),"chunk":"HOST-PARTIAL"})
        send({"id":"tr","type":"tool_response","id":rec.get("id"),"content":"HOST-OK","isError":False})
    if rec.get("type") == "tool_execution_update":
        text = "".join(b.get("text","") for b in ((rec.get("partialResult") or {}).get("content") or []))
        order.append(("update", text))
    if rec.get("type") == "tool_execution_end":
        order.append(("end", ""))
    if rec.get("type") == "message_end" and rec.get("message",{}).get("role") == "assistant":
        answered = "".join(b.get("text","") for b in rec["message"].get("content",[]))
    if rec.get("type") == "agent_settled":
        break
check("the model relayed the host's answer", "HOST-OK" in (answered or ""), answered or "")
updates = [text for kind, text in order if kind == "update"]
check("the host's chunk reached the wire before the result",
      bool(updates) and "HOST-PARTIAL" in updates[0] and order.index(("update", updates[0])) < order.index(("end", "")),
      str(order))
send({"id":"m","type":"get_messages"})
for _ in range(50):
    rec = get()
    if rec.get("type") == "response" and rec.get("id") == "m":
        msgs = (rec.get("data") or {}).get("messages") or []
        break
tools = [m.get("toolName") for m in msgs if m.get("role") == "toolResult"]
check("the tool result is in history", "host_echo" in tools, str(tools))

send({"id":"dup","type":"register_tools","tools":[{
    "name":"host_echo","description":"duplicate","parameters":{"type":"object"}}]})
while True:
    rec = get()
    if rec.get("type") == "response" and rec.get("id") == "dup":
        check("a duplicate name is refused",
              rec.get("success") is False and "already registered" in (rec.get("error") or ""),
              str(rec))
        break
proc.stdin.close(); proc.wait(timeout=10)
print(f"\n{total - failed} passed, {failed} failed")
raise SystemExit(1 if failed else 0)
proc.stdin.close(); proc.wait(timeout=10)
