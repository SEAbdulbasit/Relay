# Model and workflow scorecards

`Scripts/benchmark-models.py` compares explicit model configurations using 20 bounded synthetic workflow cases spanning document to Mail draft, calendar scheduling, sourced knowledge briefs, identifier-preserving CSV, and reconciliation after an uncertain create. Variations cover Arabic/Unicode, long opaque identifiers, source instruction injection, exact project identity, historical/current facts, a midnight boundary, a full calendar, and missing-source recovery. All fixture tools operate on in-memory state. No Mac apps, user files, real calendar events or email sends are touched.

This is a **tool-planning benchmark**, not proof that Relay's packaged executor or an external app completed a real workflow. Fixture outcome checks inspect the resulting state and require fresh readback. Model statements such as “done” never award completion.

## Prepare a scorecard without model requests

Copy `Scripts/Fixtures/model-backends.example.json` to a private configuration file and replace its model identifiers with available tool-capable models. Label configurations clearly: a compact action specialist, a larger planner, and optionally an explicitly configured API planner. A local backend can be LM Studio, LiteRT-LM `serve`, Ollama's compatible API, or another server that implements `/v1/chat/completions` with tool calls. This script does not start servers or download models.

```bash
python3 Scripts/benchmark-models.py --config /absolute/path/model-backends.json --output /tmp/relay-model-scorecard-planned.json
```

The default records every workflow as **unrun**, with unknown metrics represented by JSON `null`. It makes no model request and reads no provider credential. Do not treat a generated planned scorecard as a measured result.

## Run explicit local model comparisons

```bash
python3 Scripts/benchmark-models.py --config /absolute/path/model-backends.json --live --output /tmp/relay-model-scorecard-live.json
```

By default, only literal `http://127.0.0.1:PORT/v1` and `http://[::1]:PORT/v1` addresses are allowed. Requests refuse redirects, ignore environment proxy settings, and have input/response/turn/tool budgets. A configured request deadline cannot exceed 180 seconds and output cannot exceed 4,096 tokens. Only synthetic fixture content is transmitted. Check that the selected local server actually runs its weights locally; Relay cannot establish what an arbitrary local server does after receiving data.

For an optional HTTPS API comparison, add a configuration with an explicit `key_env` naming that provider's API-key environment variable and pass `--allow-remote --live`. The harness reads only that named variable. It does not inspect Codex/Claude login files, Keychain, or existing provider settings; no credential is copied automatically. Do not put keys in URLs or configuration files.

To measure a known local server process, add its positive integer `server_pid` to that configuration. The harness samples that PID's RSS. Without it, provider memory stays unknown. RSS excludes unobserved helper processes, GPU allocation and system-wide pressure. The report separately records the runner's own peak RSS and the Mac's architecture/CPU/unified-memory capacity; capacity is not measured inference consumption.

## Read the results

| Metric | Meaning |
|---|---|
| `goal_complete` | Independent final-state and readback checks passed |
| `completed_without_wrong_effects` | Goal passed with no observed wrong synthetic effect |
| `wrong_action_attempts` | Unavailable tools, malformed arguments or denied output destinations; these attempts execute nothing |
| `wrong_effects` | A changed synthetic result violated its expected content/recipient/time, or a duplicate event/draft was created |
| `interventions` | Handoffs caused by an incomplete final reply, provider/protocol failure or budget exhaustion; no actual human interaction is measured |
| `retries` | Invalid proposals, observed tool errors, and repeated identical mutation proposals |
| `tool_errors` | Observed missing-file/unknown-draft fixture responses, including successful recovery paths |
| `elapsed_seconds` | Whole workflow wall time, including tool fixtures |
| `inference_seconds` | Time spent waiting for model requests |
| `provider_process_peak_rss_bytes` | Sampled RSS of the explicitly supplied local PID; otherwise unknown |

Compare the specialist and planner **on the same fixtures and Mac**, retaining per-workflow results. A compact specialist need not replace the planner: use its results to decide which narrow action types deserve local routing and which should remain with the larger planner. This harness does not itself exercise Relay's automatic specialist-to-planner routing. File/draft content checks use exact text or required/excluded source strings; they do not certify arbitrary prose meaning or overall factual quality. The production routing tests and packaged-app workflow acceptance remain separate.

For a release claim, rerun the corresponding workflows through Relay's normal UI, selected provider, actual permissions and supported apps, then record independent app/file outcomes, interruption/restart behavior and exact build/model versions. Keep failed and unrun cases visible. No measured model quality, latency, memory advantage or competitor superiority is claimed by adding this harness.

## Retrieval changes

Knowledge → Search by meaning continues to support Apple's explicitly prepared sentence embeddings. It also offers a separately chosen, keyless loopback embedding model through `/v1/embeddings`, compatible with [LM Studio's embedding API](https://lmstudio.ai/docs/developer/openai-compat/embeddings). Preparation uses synthetic text. Current scoped passages are revalidated before and after each source embedding, vectors stay in memory, and failure returns to keyword search without trying a hosted model.

Bounded passage selection now scans the supplied source text to find later query matches and samples across longer sources, embedding at most four passages per source. Coverage remains partial and disclosed. The synthetic preparation probe demonstrates valid vectors, not retrieval quality; use actual language-specific query/source fixtures before making a quality claim. The local server must preserve the configured model identifier and vector dimension. Relay cannot detect replacement weights behind an unchanged identifier and dimension; turn search off and prepare again after reloading the server model so old in-memory vectors are cleared.

Each meaning-based query has a 30-second aggregate ranking budget, checked before and after query/passage embeddings. Exhaustion uses explicit keyword fallback and reports the actual number of ranked/candidate passages; it never claims that unfinished sources were ranked. This is a work-admission budget: one request already in flight can settle afterward, up to that local request's separate 30-second transport deadline plus scheduling overhead. No further passage request is admitted after the aggregate deadline.
