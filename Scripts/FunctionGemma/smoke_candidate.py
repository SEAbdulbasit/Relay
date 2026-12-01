#!/usr/bin/env python3
"""One public capability probe, over real HTTP/SSE, without tool execution."""
import argparse
import hashlib
import http.client
import json
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", required=True, type=int)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--manifest", type=Path)
    args = parser.parse_args()
    # Leave the first connection object alive while opening the second. A
    # single-thread server must explicitly close keepalive responses or the
    # second independent URLSession/connection can remain blocked indefinitely.
    first = http.client.HTTPConnection("127.0.0.1", args.port, timeout=5)
    first.request("GET", "/v1/models", headers={"Connection": "keep-alive"})
    response = first.getresponse()
    listing = json.loads(response.read())
    if response.getheader("Connection", "").lower() != "close":
        raise ValueError("The serialized server did not close its first keepalive response.")
    model = listing["data"][0]
    second = http.client.HTTPConnection("127.0.0.1", args.port, timeout=5)
    second.request("GET", "/health")
    health = second.getresponse()
    if health.status != 200:
        raise ValueError("An independent second connection could not reach the server.")
    health.read(); second.close(); first.close()
    if args.manifest:
        expected = json.loads(args.manifest.read_text())
        if model["id"] != expected["model_id"] or model["artifact_sha256"] != expected["artifact_sha256"]:
            raise ValueError("The serving model differs from the sealed artifact.")
    request = {"model": model["id"], "messages": [
        {"role": "system", "content": "You are a model that can do function calling with the following functions. Return one list_apps tool call with no arguments. This is a synthetic capability check; no tool will be executed."},
        {"role": "user", "content": "List installed apps."}],
        "tools": [{"type": "function", "function": {"name": "list_apps",
            "description": "List running/installed apps; act by returned bundle IDs.",
            "parameters": {"type": "object", "properties": {}, "required": [], "additionalProperties": False}}}],
        "temperature": 0.15, "max_tokens": 1536, "stream": True}
    payload = json.dumps(request, ensure_ascii=False).encode()
    connection = http.client.HTTPConnection("127.0.0.1", args.port, timeout=90)
    connection.request("POST", "/v1/chat/completions", payload, {"Content-Type": "application/json"})
    reply = connection.getresponse(); wire = reply.read(1024 * 1024 + 1)
    if reply.status != 200 or len(wire) > 1024 * 1024 or reply.getheader("Connection", "").lower() != "close":
        raise ValueError(f"The real candidate capability generation failed: HTTP {reply.status}; {wire[:500]!r}")
    connection.close()
    events = [json.loads(line[6:]) for line in wire.decode().splitlines()
              if line.startswith("data: ") and line != "data: [DONE]"]
    calls, content, finish, response_id = [], "", None, None
    for event in events:
        response_id = event["id"]
        for choice in event["choices"]:
            content += choice.get("delta", {}).get("content", "")
            calls.extend(choice.get("delta", {}).get("tool_calls", []))
            finish = choice.get("finish_reason") or finish
    if len(calls) != 1 or content or finish != "tool_calls" or b"data: [DONE]" not in wire:
        raise ValueError("The real candidate did not produce one completed structured capability proposal.")
    call = calls[0]
    if call["function"]["name"] != "list_apps" or json.loads(call["function"]["arguments"]) != {} or not call["id"]:
        raise ValueError("The real candidate capability proposal changed the expected action or arguments.")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps({"passed": True, "model": model, "response_id": response_id,
        "tool_call_id": call["id"], "finish_reason": finish, "independent_connections_closed": True,
        "request_sha256": hashlib.sha256(payload).hexdigest(), "wire_sha256": hashlib.sha256(wire).hexdigest(),
        "no_tool_executed": True}, indent=2) + "\n")
    print(args.output.read_text(), flush=True)


if __name__ == "__main__":
    main()
