#!/usr/bin/env python3
"""Conformance checks for harness-rpc's pi wire on stdio (strict JSONL).

    DEEPSEEK_API_KEY=... scripts/rpc-conformance.py [--binary PATH] [--keep]

Exits 0 when every check passes, 1 when one fails, 2 when the binary is missing.
"""

import argparse
import json
import os
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BINARY = os.path.join(ROOT, ".build", "debug", "harness-rpc")
MODEL = "deepseek-flash"
_STOP = object()


class CheckFailed(AssertionError):
    pass


class ProtocolError(RuntimeError):
    pass


def require(condition, message):
    if not condition:
        raise CheckFailed(message)


class RPC:
    """One harness-rpc process; reader threads feed parsed records to a queue.

    stdout is read as bytes with binary readline, which splits on LF only;
    select() on the same buffered stream could hide buffered lines.
    """

    def __init__(self, binary, session_dir, api_key, timeout):
        # harness-rpc exits when it starts without a key. Only the prompt checks
        # need one and they are skipped when it is absent, so a placeholder
        # keeps the offline checks runnable with no key at all.
        args = [binary, "--model", MODEL, "--session-dir", session_dir,
                "--api-key", api_key or "conformance-no-key"]
        self.timeout = timeout
        self.records = queue.Queue()
        self.events = []
        self.stderr = []
        self.next_id = 0
        self.process = subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, cwd=ROOT)
        self.readers = [threading.Thread(target=target, daemon=True)
                        for target in (self._read_stdout, self._read_stderr)]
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
                    self.records.put(json.loads(line))
                except (json.JSONDecodeError, UnicodeDecodeError) as error:
                    self.records.put({"type": "malformed", "error": str(error),
                                      "raw": line[:200].decode("utf-8", "replace")})
        finally:
            self.records.put(_STOP)

    def _read_stderr(self):
        for raw in self.process.stderr:
            self.stderr.append(raw.decode("utf-8", "replace").rstrip())
            del self.stderr[:-20]

    def _next(self, deadline):
        try:
            record = self.records.get(timeout=max(deadline - time.monotonic(), 0))
        except queue.Empty:
            raise TimeoutError("timed out waiting for a record") from None
        if record is _STOP:
            # Keep the sentinel so later waits report the same exit.
            self.records.put(_STOP)
            detail = "\n".join(self.stderr) or "no stderr output"
            raise ProtocolError(f"harness-rpc exited with {self.process.wait()}: {detail}")
        if record.get("type") == "malformed":
            raise ProtocolError(f"unreadable record: {record['error']}: {record['raw']!r}")
        return record

    def call(self, command, timeout=None):
        """Send one command and return its response, keeping events seen meanwhile."""
        self.next_id += 1
        request_id = str(self.next_id)
        try:
            self.process.stdin.write(json.dumps(dict(command, id=request_id)).encode() + b"\n")
            self.process.stdin.flush()
        except OSError as error:
            raise ProtocolError(f"cannot write {command['type']}: {error}") from None
        deadline = time.monotonic() + (timeout or self.timeout)
        while True:
            record = self._next(deadline)
            if record.get("type") != "response":
                self.events.append(record)
            elif record.get("id") == request_id:
                return record

    def wait_settled(self, start, timeout=None):
        """Return the events from `start` through the run's agent_settled."""
        deadline = time.monotonic() + (timeout or self.timeout)
        while True:
            for record in self.events[start:]:
                if record.get("type") == "agent_settled":
                    return self.events[start:]
            self.events.append(self._next(deadline))

    def close(self):
        # Close stdin first for an orderly shutdown, then insist on an exit.
        try:
            self.process.stdin.close()
        except OSError:
            pass
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        for reader in self.readers:
            reader.join(timeout=2)
        for stream in (self.process.stdout, self.process.stderr):
            stream.close()


def data_of(client, command):
    response = client.call(command)
    require(response.get("success") is True,
            f"{command['type']} failed: {response.get('error')!r}")
    return response.get("data") or {}

def state_of(client):
    return data_of(client, {"type": "get_state"})


def check_get_state(client):
    data = state_of(client)
    require((data.get("model") or {}).get("id") == MODEL,
            f"model.id was {(data.get('model') or {}).get('id')!r}")
    require(data.get("isStreaming") is False, f"isStreaming was {data.get('isStreaming')!r}")
    require(data.get("messageCount") == 0, f"messageCount was {data.get('messageCount')!r}")
    return f"model {MODEL}, isStreaming false, messageCount 0"


def check_thinking_levels(client):
    levels = data_of(client, {"type": "get_available_thinking_levels"}).get("levels") or []
    for level in ("off", "high"):
        require(level in levels, f"{level!r} missing from {levels!r}")
    return "off, high in " + ", ".join(levels)


def check_models(client):
    models = data_of(client, {"type": "get_available_models"}).get("models") or []
    matches = [model for model in models if model.get("id") == MODEL]
    require(matches, f"no {MODEL} in {[m.get('id') for m in models]!r}")
    window = matches[0].get("contextWindow")
    require(isinstance(window, int) and window > 0, f"contextWindow was {window!r}")
    return f"{MODEL} contextWindow {window}"


def check_set_thinking_level(client):
    data_of(client, {"type": "set_thinking_level", "level": "low"})
    level = state_of(client).get("thinkingLevel")
    require(level == "low", f"thinkingLevel was {level!r}")
    return "thinkingLevel low"


def check_set_auto_compaction(client):
    data_of(client, {"type": "set_auto_compaction", "enabled": False})
    enabled = state_of(client).get("autoCompactionEnabled")
    require(enabled is False, f"autoCompactionEnabled was {enabled!r}")
    return "autoCompactionEnabled false"


# The milestones one prompt must produce, in this order. Everything else a run
# emits (thinking deltas, usage done updates, queue updates) is ignored.
EXPECTED_MILESTONES = [
    ("agent_start", None),
    ("turn_start", None),
    ("message_start", "assistant"),
    ("message_update", "text_delta"),
    ("message_end", "assistant"),
    ("turn_end", None),
    ("agent_end", None),
    ("agent_settled", None),
]


def update_of(record):
    return record.get("assistantMessageEvent") or {}


def milestone(record):
    kind = record.get("type")
    if kind in ("message_start", "message_end"):
        return kind, (record.get("message") or {}).get("role")
    if kind == "message_update":
        return kind, update_of(record).get("type")
    return kind, None


def text_of(message):
    content = (message or {}).get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(block.get("text", "") for block in content
                       if isinstance(block, dict) and block.get("type") == "text")
    return ""


def check_prompt(client):
    start = len(client.events)
    data_of(client, {"type": "prompt", "message": "Reply with exactly: ok"})
    events = client.wait_settled(start)

    updates = [update_of(record) for record in events if record.get("type") == "message_update"]
    errors = [update.get("error") for update in updates if update.get("type") == "error"]
    require(not errors, "provider error: " + "; ".join(str(error) for error in errors))

    expected = list(EXPECTED_MILESTONES)
    seen = [milestone(record) for record in events]
    for found in seen:
        if expected and found == expected[0]:
            expected.pop(0)
    summary = ", ".join(kind if not detail else f"{kind}({detail})" for kind, detail in seen)
    missing = ", ".join(kind for kind, _ in expected)
    require(not expected, f"event order incomplete, missing {missing}; saw {summary}")

    text = "".join(update.get("delta") or "" for update in updates
                   if update.get("type") == "text_delta")
    if not text.strip():
        text = "".join(text_of(record.get("message")) for record in events
                       if record.get("type") == "message_end"
                       and (record.get("message") or {}).get("role") == "assistant")
    require("ok" in text.lower(), f"assistant text was {text!r}")
    return f"{len(EXPECTED_MILESTONES)} milestones in order, assistant said {text.strip()[:40]!r}"


def check_prompt_messages(client):
    messages = data_of(client, {"type": "get_messages"}).get("messages") or []
    roles = [message.get("role") for message in messages]
    require(roles == ["user", "assistant"], f"roles were {roles!r}")
    require("Reply with exactly: ok" in text_of(messages[0]),
            f"user text was {text_of(messages[0])!r}")
    # Shepherd treats only "stop" as a complete result.
    require(messages[1].get("stopReason") == "stop",
            f"assistant stopReason was {messages[1].get('stopReason')!r}")
    return "user, assistant with stopReason stop"

def run_check(name, client, function):
    try:
        detail = function(client)
    except (CheckFailed, ProtocolError, TimeoutError, OSError) as error:
        print(f"FAIL  {name}: {error}")
        return False
    print(f"PASS  {name}: {detail}")
    return True


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--binary", default=DEFAULT_BINARY,
                        help=f"harness-rpc executable (default {DEFAULT_BINARY})")
    parser.add_argument("--api-key", default="",
                        help="key for the prompt checks (default $DEEPSEEK_API_KEY)")
    parser.add_argument("--timeout", type=float, default=60.0,
                        help="seconds to wait for each response or run (default 60)")
    parser.add_argument("--keep", action="store_true", help="keep the temp session directory")
    return parser.parse_args(argv)


def check_compact(client):
    start = len(client.events)
    response = client.call({"type": "compact"})
    require(response.get("success") is True, f"compact failed: {response.get('error')!r}")
    data = response.get("data") or {}
    for key in ("summary", "tokensBefore", "estimatedTokensAfter"):
        require(key in data, f"compact response is missing {key}")
    kinds = [event.get("type") for event in client.events[start:]]
    require(kinds == ["compaction_start", "compaction_end"], f"compaction events were {kinds}")
    return "compaction_start/end and pi's result keys"


def check_tool_streaming(client):
    start = len(client.events)
    response = client.call({
        "type": "prompt",
        "message": "Run this shell command: echo first; sleep 1; echo second. Then reply with just: done",
    })
    require(response.get("success") is True, f"prompt failed: {response.get('error')!r}")
    events = client.wait_settled(start)
    kinds = [event.get("type") for event in events]
    updates = [event for event in events if event.get("type") == "tool_execution_update"]
    require(updates, "no tool_execution_update while the command ran")
    text = "".join(
        block.get("text", "")
        for update in updates
        for block in ((update.get("partialResult") or {}).get("content") or [])
    )
    require("first" in text or "second" in text, f"streamed output was {text!r}")
    require(update_name := updates[0].get("toolName"), "tool_execution_update carried no tool name")
    require(kinds.index("tool_execution_update") < kinds.index("tool_execution_end"),
            "partial output arrived after the tool result")
    # The model's own tool call is streamed before it runs.
    update_types = [
        (event.get("assistantMessageEvent") or {}).get("type")
        for event in events
        if event.get("type") == "message_update"
    ]
    require("toolcall_start" in update_types and "toolcall_end" in update_types,
            f"toolcall deltas were {update_types!r}")
    return f"{len(updates)} update(s) from {update_name}"


def main(argv=None):
    args = parse_args(argv)
    binary = os.path.abspath(args.binary)
    if not os.path.isfile(binary):
        print(f"error: {binary} not found; build it with `swift build --product harness-rpc`",
              file=sys.stderr)
        return 2
    if not os.access(binary, os.X_OK):
        print(f"error: {binary} is not executable", file=sys.stderr)
        return 2

    api_key = args.api_key or os.environ.get("DEEPSEEK_API_KEY", "")
    session_dir = tempfile.mkdtemp(prefix="harness-rpc-conformance-")
    client = None
    try:
        print(f"binary: {binary}")
        print(f"session dir: {session_dir}")
        try:
            client = RPC(binary, session_dir, api_key, args.timeout)
        except OSError as error:
            print(f"FAIL  start: {error}")
            return 1

        checks = [
            ("get_state", check_get_state),
            ("get_available_thinking_levels", check_thinking_levels),
            ("get_available_models", check_models),
            ("set_thinking_level(low)", check_set_thinking_level),
            ("set_auto_compaction(false)", check_set_auto_compaction),
        ]
        if api_key:
            checks += [("prompt event order", check_prompt),
                       ("get_messages after prompt", check_prompt_messages),
                       ("compact events and result", check_compact),
                       ("tool output while it runs", check_tool_streaming)]

        failed = sum(0 if run_check(name, client, function) else 1
                     for name, function in checks)
        if not api_key:
            for name in ("prompt event order", "get_messages after prompt",
                         "compact events and result", "tool output while it runs"):
                print(f"SKIP  {name}: no API key "
                      "(set DEEPSEEK_API_KEY or pass --api-key)")
        print(f"\n{len(checks) - failed} passed, {failed} failed")
        return 1 if failed else 0
    finally:
        if client is not None:
            client.close()
        if args.keep:
            print(f"kept session dir: {session_dir}")
        else:
            shutil.rmtree(session_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
