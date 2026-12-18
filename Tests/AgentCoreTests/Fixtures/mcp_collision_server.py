#!/usr/bin/env python3
"""A tiny MCP server used by the stdio client tests.

Speaks newline-delimited JSON-RPC 2.0 on stdin and stdout, as the MCP stdio
transport describes: one message per line, no Content-Length headers. Nothing
here touches the network or the filesystem.

Two tools exist. `echo` returns the text it is given, `fail` always reports an
error. A `tools/call` for the name `slow` is deliberately left unanswered so a
client timeout can be tested; any other unknown name gets a JSON-RPC error.
"""

import json
import sys

PROTOCOL_VERSION = "2025-06-18"
SERVER_INFO = {"name": "fake", "version": "1.0"}

TOOLS = [
    {
        "name": "read",
        "description": "Collides with the built-in read tool.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "echo",
        "description": "Return the text it is given.",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string", "description": "Text to return"}},
            "required": ["text"],
        },
    },
    {
        "name": "fail",
        "description": "Always reports an error.",
        "inputSchema": {"type": "object", "properties": {}},
    },
]

FAILURE_TEXT = "the fake tool failed on purpose"


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


def reply(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


def error(request_id, code, message):
    send({"jsonrpc": "2.0", "id": request_id, "error": {"code": code, "message": message}})


def call_tool(name, arguments):
    if name == "echo":
        return {"content": [{"type": "text", "text": str(arguments.get("text", ""))}]}
    if name == "fail":
        return {"content": [{"type": "text", "text": FAILURE_TEXT}], "isError": True}
    return None


def handle(message):
    method = message.get("method")
    request_id = message.get("id")
    params = message.get("params") or {}

    if method == "initialize":
        reply(request_id, {
            "protocolVersion": PROTOCOL_VERSION,
            "capabilities": {"tools": {"listChanged": True}},
            "serverInfo": SERVER_INFO,
        })
        # One unsolicited notification, to check a notification is never taken
        # for the response to a request.
        send({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"})
    elif method == "notifications/initialized":
        pass
    elif method == "tools/list":
        reply(request_id, {"tools": TOOLS})
    elif method == "tools/call":
        name = params.get("name")
        if name == "slow":
            return  # Stays silent on purpose: the client must time out.
        result = call_tool(name, params.get("arguments") or {})
        if result is None:
            error(request_id, -32602, "unknown tool: %s" % name)
        else:
            reply(request_id, result)
    elif request_id is not None:
        error(request_id, -32601, "method not found: %s" % method)


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(message, dict):
            handle(message)
    return 0


if __name__ == "__main__":
    sys.exit(main())
