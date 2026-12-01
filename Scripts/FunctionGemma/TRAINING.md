# Local FunctionGemma candidate

These scripts train real LoRA weights and serve that learned model through an
OpenAI-compatible loopback endpoint. They do not execute tools. Relay retains
ordinary schema validation, source scope, review, execution and verification.

The public base is `mlx-community/functiongemma-270m-it-bf16`, revision
`bb327a9ad61044e1496a2bee2365a6b6a6684c72`, attributed by its publisher to
`google/functiongemma-270m-it`. It is a community conversion under the Gemma
license, not a new Google checkpoint. `download_base.py` checks the publisher's
LFS SHA256 or Git identity for every file and saves a SHA256 inventory. It uses
no account token and does not circumvent gated upstream access.

The measured training environment is Python 3.12.13, MLX 0.32.5, MLX-LM 0.32.2,
Transformers 5.24.1, on an Apple M1 Pro with 32 GiB unified memory. Training and
the default serving command use the Metal GPU and BF16 weights without
quantization. Dependencies are pinned in `requirements.lock`.

From the repository root, use an isolated environment and caches:

```sh
uv venv --python 3.12 /tmp/relay-fg-tuning/venv
UV_CACHE_DIR=/tmp/relay-fg-tuning/uv-cache uv pip install \
  --python /tmp/relay-fg-tuning/venv/bin/python \
  -r Scripts/FunctionGemma/requirements.lock
/tmp/relay-fg-tuning/venv/bin/python Scripts/FunctionGemma/download_base.py \
  --output /tmp/relay-fg-tuning/base
/tmp/relay-fg-tuning/venv/bin/python Scripts/FunctionGemma/train_candidate.py \
  --base /tmp/relay-fg-tuning/base \
  --data /tmp/relay-functiongemma-corpus-v2/training \
  --output /tmp/relay-fg-tuning/run-v2
```

Training renders the published template for every native `messages` + `tools`
record and validates an exact assistant masking boundary. It refuses to truncate
targets. Only `train.jsonl` and `valid.jsonl` are copied into the training run;
test and holdout files are never opened by the trainer. The default is 1200
microsteps, batch size 2, gradient accumulation 2: 2400 examples seen and 600
optimizer updates. Learned checkpoints are selected by minimum full-dev loss,
with the untrained baseline excluded. The selected adapter and actual counts
are recorded in `TRAINING_PROVENANCE.json` and `learning-metrics.json`.

Fuse the selected learned adapter into portable MLX weights locally:

```sh
HF_HOME=/tmp/relay-fg-tuning/hf-cache HF_HUB_OFFLINE=1 \
  /tmp/relay-fg-tuning/venv/bin/python -m mlx_lm fuse \
  --model /tmp/relay-fg-tuning/base \
  --adapter-path /tmp/relay-fg-tuning/run-v2/selected-adapter \
  --save-path /tmp/relay-fg-tuning/candidate-fused
```

Serve the fused candidate using the same command used for qualification:

```sh
/tmp/relay-fg-tuning/venv/bin/python Scripts/FunctionGemma/serve_candidate.py \
  --model /tmp/relay-fg-tuning/candidate-fused \
  --host 127.0.0.1 --port 8765 --device gpu \
  --trace-dir /tmp/relay-fg-tuning/qualification-traces
```

In Relay's optional **Action model** local-server setup, use `http://127.0.0.1:8765/v1` and the explicit
model ID printed at startup or returned by `/v1/models`. It is
`relay-functiongemma-<weights-and-tokenizer-fingerprint>` and changes when the
actual served artifact changes. Run normal **Check & use** before any
candidate workflow. Keep the workspace planner selected for broader reasoning
and result summaries. A successful handshake alone does not qualify task accuracy.

Corpus production is documented in [CORPUS.md](CORPUS.md) with the frozen
generator and its offline contract tests. The selected run uses v2 train/dev
only; the v1 menu-size confound was corrected before training began. Do not
include separate held-out cases in a candidate bundle or open them during fitting.
From the matching source checkout, regenerate into a fresh directory with
`python3 Scripts/FunctionGemma/corpus_generator.py --output /tmp/relay-functiongemma-corpus-v2-reproduction`.
Only the resulting `training/train.jsonl` and `training/valid.jsonl` may be
consumed by this trainer. The bundle records the source generator's hash and
includes the exact consumed train/dev exports, without bundling held-out cases
or generator templates into the model runtime package.

The serving process uses temperature 0.15 by default (or the explicit request
temperature), top-k 64 and top-p 0.95, and the model's native function-response and end-of-turn
tokens. Its strict parser examines generated syntax only. It preserves literal
argument bytes and types; it rejects malformed markers, partial calls, repeated
calls and trailing garbage instead of repairing them or counting them as
abstention. Real natural language with no calls remains a no-call response.
Neither request keywords nor expected answers select a tool in the server.

Before applying the native template, consecutive initial system/developer
messages are joined into one developer turn using two newlines, matching
Relay's native provider translation. Every instruction's content and order is
preserved; later user/assistant/tool messages remain untouched. Trace prompt
fingerprints always bind the original pre-translation messages, with an
additional digest of the rendered native prompt.

`--trace-dir` explicitly enables local synthetic diagnostics; omit it during
normal use to keep raw requests and generations in memory only. Traces are keyed by response ID. They
include exact raw generation, token IDs, stop token, parser outcome, complete
parsed calls, timestamp and prompt/schema SHA256. HTTP errors are failures;
they are not model abstentions. SSE emits only the settled proposal, with normal
tool-call IDs, indices, terminal finish reason, optional usage and `[DONE]`.

Freeze candidate weights, adapter, serving source, configuration and hashes
before opening the separate scored holdout. Do not choose checkpoints or change
training settings using held-out results. No script uploads or publishes data
or weights; redistribution still requires the applicable Gemma terms and notices.
