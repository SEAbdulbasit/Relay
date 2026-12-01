#!/usr/bin/env python3
"""Serve learned MLX weights on literal loopback with strict FunctionGemma IO.

The model chooses its output. This server only renders its published template,
stops at native turn/response tokens, and decodes completed formal syntax. It
never executes a tool, matches a request to an action, or repairs arguments.
"""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import select
import socket
import sys
import tempfile
import time
import uuid

from strict_function_format import FormatError, parse_generated
from prompt_format import coalesce_leading_policies


def digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def file_digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for part in iter(lambda: source.read(4 * 1024 * 1024), b""):
            checksum.update(part)
    return checksum.hexdigest()


def artifact_identity(model_path, adapter_path=None):
    files = sorted(model_path.glob("*.safetensors"))
    files += [model_path / name for name in ["config.json", "generation_config.json", "model.safetensors.index.json",
                                           "tokenizer_config.json", "tokenizer.json", "chat_template.jinja"] if (model_path / name).is_file()]
    identity = [{"file": path.name, "sha256": file_digest(path)} for path in files]
    if adapter_path:
        identity += [{"file": "adapter/" + path.name, "sha256": file_digest(path)}
                     for path in sorted(adapter_path.glob("*")) if path.is_file()]
    return identity, digest(identity)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--adapter-path", type=Path)
    parser.add_argument("--model-id", help="Optional label ending in the actual model fingerprint printed at startup.")
    parser.add_argument("--host", choices=["127.0.0.1"], default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--trace-dir", type=Path, help="Opt in to raw local synthetic qualification traces; default keeps requests in memory only.")
    parser.add_argument("--device", choices=["gpu", "cpu"], default="gpu")
    args = parser.parse_args()
    model_path = args.model.resolve(strict=True)
    trace_dir = args.trace_dir.resolve() if args.trace_dir else None
    if trace_dir:
        trace_dir.mkdir(parents=True, exist_ok=True)
    runtime_directory = tempfile.TemporaryDirectory(prefix="relay-functiongemma-runtime-", dir=trace_dir)
    identity, artifact_sha256 = artifact_identity(model_path, args.adapter_path.resolve(strict=True) if args.adapter_path else None)
    fingerprint = artifact_sha256[:16]
    provenance_file = model_path / "MODEL_PROVENANCE.json"
    provenance_sha256 = file_digest(provenance_file) if provenance_file.is_file() else None
    if args.model_id is None:
        args.model_id = "relay-functiongemma-" + fingerprint
    elif not args.model_id.endswith(fingerprint):
        parser.error("A custom model ID must end in its actual weights/tokenizer fingerprint: " + fingerprint)
    os.environ.update({"HF_HOME": str(Path(runtime_directory.name) / "hf-cache"), "HF_HUB_OFFLINE": "1",
                       "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1", "HF_HUB_DISABLE_TELEMETRY": "1"})
    import mlx.core as mx
    from mlx.utils import tree_flatten
    from mlx_lm import load, stream_generate
    from mlx_lm.sample_utils import make_sampler

    mx.set_default_device(mx.gpu if args.device == "gpu" else mx.cpu)
    mx.set_memory_limit(8 * 1024**3)
    mx.set_cache_limit(256 * 1024**2)
    model, tokenizer = load(str(model_path),
        adapter_path=str(args.adapter_path.resolve(strict=True)) if args.adapter_path else None,
        trust_remote_code=False)
    mx.eval([value for _, value in tree_flatten(model.parameters())])
    # These are the native published template's boundaries, not textual guesses
    # about a tool. Token IDs are discovered from this actual pinned tokenizer.
    response_tokens = set(tokenizer.encode("<start_function_response>", add_special_tokens=False))
    turn_tokens = set(tokenizer.encode("<end_of_turn>", add_special_tokens=False))
    if len(response_tokens) != 1 or len(turn_tokens) != 1:
        raise RuntimeError("The candidate does not have native FunctionGemma boundary tokens.")
    tokenizer.add_eos_token("<start_function_response>")
    tokenizer.add_eos_token("<end_of_turn>")
    text_tokens = set(tokenizer.eos_token_ids) - response_tokens

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format, *values):
            # Deliberately do not log request bodies or source text.
            print(format % values, file=sys.stderr, flush=True)

        def send_json(self, status, value):
            body = json.dumps(value, ensure_ascii=False, allow_nan=False).encode()
            self.close_connection = True
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/v1/models":
                self.send_json(200, {"object": "list", "data": [{"id": args.model_id, "object": "model", "owned_by": "local-qualification",
                    "artifact_sha256": artifact_sha256, "provenance_sha256": provenance_sha256,
                    "format": "mlx", "weight_precision": "bf16", "device": args.device}]})
            elif self.path == "/health":
                self.send_json(200, {"ready": True, "model": args.model_id, "device": args.device,
                    "artifact_sha256": artifact_sha256, "provenance_sha256": provenance_sha256})
            else:
                self.send_json(404, {"error": {"type": "not_found"}})

        def do_POST(self):
            if self.path != "/v1/chat/completions":
                self.send_json(404, {"error": {"type": "not_found"}}); return
            request_id = "fg-" + uuid.uuid4().hex
            trace = {"request_id": request_id, "response_id": request_id, "timestamp_unix": time.time(),
                     "parser_outcome": "request_error", "raw_text": "", "generated_token_ids": []}
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 1 <= length <= 128 * 1024:
                    raise ValueError("Request exceeds its bounded protocol size.")
                request = json.loads(self.rfile.read(length))
                if request.get("model") != args.model_id:
                    raise ValueError("Choose the explicit served candidate model ID.")
                messages, tools = request.get("messages"), request.get("tools", [])
                if not isinstance(messages, list) or not 1 <= len(messages) <= 64 or not isinstance(tools, list) or len(tools) > 8:
                    raise ValueError("Invalid messages or tool menu.")
                if any(not isinstance(message.get("content", ""), str) for message in messages):
                    raise ValueError("This qualification endpoint accepts text only.")
                trace.update({"prompt_sha256": digest(messages), "tool_schema_sha256": digest(tools)})
                max_tokens = request.get("max_tokens", 1536)
                if not isinstance(max_tokens, int) or not 1 <= max_tokens <= 1536:
                    raise ValueError("Use a generation budget from one to 1536 tokens.")
                temperature = request.get("temperature", 0.15)
                if isinstance(temperature, bool) or not isinstance(temperature, (int, float)) or not 0 <= temperature <= 2:
                    raise ValueError("Invalid sampling temperature.")
                translated = coalesce_leading_policies(messages)
                prompt = tokenizer.apply_chat_template(translated, tools=tools or None,
                    add_generation_prompt=True, tokenize=False)
                trace["rendered_prompt_sha256"] = hashlib.sha256(prompt.encode()).hexdigest()
                tokens = tokenizer.encode(prompt, add_special_tokens=False)
                if len(tokens) > 4096:
                    raise ValueError("The candidate request exceeds its local context budget.")
                started = time.monotonic()
                generated, raw_parts, last = [], [], None
                # A fresh native cache per request. Weights remain resident;
                # conversation KV state never crosses requests or roles.
                generator = stream_generate(model, tokenizer, prompt=tokens, max_tokens=max_tokens,
                    sampler=make_sampler(temp=float(temperature), top_p=0.95, top_k=64))
                try:
                    for response in generator:
                        generated.append(response.token); raw_parts.append(response.text); last = response
                        if time.monotonic() - started > 90:
                            raise FormatError("Native candidate inference exceeded its time budget.")
                        if select.select([self.connection], [], [], 0)[0]:
                            if self.connection.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"":
                                raise BrokenPipeError("The requesting client disconnected.")
                finally:
                    generator.close()
                raw = "".join(raw_parts)
                trace.update({"raw_text": raw, "generated_token_ids": generated,
                    "stop_token": last.token if last else None,
                    "generation_finish_reason": last.finish_reason if last else None,
                    "prompt_tokens": len(tokens), "generation_tokens": len(generated),
                    "inference_seconds": time.monotonic() - started})
                if last is None:
                    raise FormatError("No generation returned.")
                parsed = parse_generated(raw, finish_reason=last.finish_reason, stop_token=last.token,
                    response_tokens=response_tokens, text_tokens=text_tokens)
                calls = []
                if parsed["function"] is not None:
                    function = parsed["function"]
                    calls = [{"id": "call_" + uuid.uuid4().hex, "type": "function", "function": {
                        "name": function["name"], "arguments": json.dumps(function["arguments"], ensure_ascii=False, separators=(",", ":"))}}]
                trace.update({"parser_outcome": "typed_calls" if calls else "no_call", "parsed_calls": calls})
                finish = "tool_calls" if calls else "stop"
                usage = {"prompt_tokens": len(tokens), "completion_tokens": len(generated), "total_tokens": len(tokens) + len(generated)}
                if request.get("stream", False):
                    delta = {"role": "assistant", "content": parsed["content"]}
                    if calls:
                        delta["tool_calls"] = [dict(calls[0], index=0)]
                    common = {"id": request_id, "object": "chat.completion.chunk", "created": int(time.time()), "model": args.model_id}
                    chunks = [dict(common, choices=[{"index": 0, "delta": delta, "finish_reason": None}]),
                              dict(common, choices=[{"index": 0, "delta": {}, "finish_reason": finish}])]
                    if request.get("stream_options", {}).get("include_usage"):
                        chunks.append(dict(common, choices=[], usage=usage))
                    wire = "".join("data: " + json.dumps(chunk, ensure_ascii=False) + "\n\n" for chunk in chunks) + "data: [DONE]\n\n"
                    self.send_response(200)
                    self.close_connection = True
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(wire.encode())))
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Connection", "close")
                    self.end_headers(); self.wfile.write(wire.encode())
                else:
                    message = {"role": "assistant", "content": parsed["content"]}
                    if calls: message["tool_calls"] = calls
                    self.send_json(200, {"id": request_id, "object": "chat.completion", "created": int(time.time()),
                        "model": args.model_id, "choices": [{"index": 0, "message": message, "finish_reason": finish}], "usage": usage})
            except (FormatError, ValueError, KeyError, TypeError) as error:
                trace["parser_outcome"] = "truncated" if trace.get("generation_finish_reason") == "length" else "malformed"
                trace["error_type"] = type(error).__name__
                self.send_json(422, {"id": request_id, "error": {"type": "model_protocol_error", "message": str(error)}})
            except (BrokenPipeError, ConnectionResetError):
                trace["parser_outcome"] = "cancelled"
            except Exception as error:
                trace.update({"parser_outcome": "runtime_error", "error_type": type(error).__name__})
                self.send_json(500, {"id": request_id, "error": {"type": "candidate_runtime_error"}})
            finally:
                if trace_dir:
                    (trace_dir / (request_id + ".json")).write_text(json.dumps(trace, ensure_ascii=False, indent=2) + "\n")
                mx.clear_cache()

    server = HTTPServer((args.host, args.port), Handler)
    print(json.dumps({"ready": True, "port": server.server_address[1], "model_id": args.model_id,
                      "model_fingerprint": fingerprint, "raw_tracing": trace_dir is not None,
                      "artifact_sha256": artifact_sha256, "provenance_sha256": provenance_sha256,
                      "sampling_profile": {"temperature_default": 0.15, "top_p": 0.95, "top_k": 64, "maximum_output_tokens": 1536},
                      "device": args.device, "response_stop_tokens": sorted(response_tokens),
                      "text_stop_tokens": sorted(text_tokens)}), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
