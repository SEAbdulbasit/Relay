# Actual-app specialist evaluation harness

The decision rule is fixed in [FunctionGemma qualification](functiongemma-specialist-qualification.md). This harness measures one blinded role per invocation so the comparison can run while training continues. A completed test means measurement completed; it does not mean the model qualified. Read both summary files.

## Freeze and inputs

Use the same `test.jsonl`, `tool-schemas.json`, planner, output directory, and synthetic fixtures for both roles. Freeze and record both input SHA-256 values before the first model request. The harness refuses different hashes, changed Relay schemas, or anything other than 48 cases: six positives for each of the six tools and 12 negatives. The trainer must not receive the holdout.

The canonical JSONL fields are `id`, `prompt`, `developer`, `tools`, `route`, `policy_variant`, `expected`, `scope_prefix`, optional `fixture_files`, and optional `fixture_directories`. Other corpus provenance fields are retained by the corpus manifest. `expected` is either `{"kind":"call","name":"...","arguments":{...}}` or `{"kind":"abstain"}`. Routes are `single_specialist`, `independent_lane`, and `raw_negative`. The declared policy variant is `sequential` or `independent`; raw negatives retain their frozen variant. Independent lanes have at most two actual Relay schemas, matching the production API. The shared fictional `/relay-synthetic/holdout` prefix is mapped consistently to one owned fixture directory; only declared positive fixtures are created.

The normal specialist session check runs first and is recorded for success or failure. A failed check keeps the app role blocked and disqualifies it; raw, nonexecuting corpus measurement still proceeds without creating readiness. Single-action and independent-lane cases use `FastActionModelRouter` with real `LocalModelClient` or `LMStudioClient` providers. The corpus already includes the sequential production prefix, so only that precise prefix is removed before `.propose()` adds it once; supplied scope context stays intact. The completion observation seam records the actual typed provider reply and effective messages before the router accepts or rejects it. If the app filters a request before inference, a separate real provider request uses the intended final prefix once and the bounded menu. Raw negatives use their declared menu; an additional raw request is needed only if the app-routed request used a different input. App refusal is reported separately and never earns model-abstention credit. No proposal-case tool is executed.

Exact positives require one supplied, schema-valid call, the expected name, original argument keys/types/values, and the production reply-size limit. JSON object ordering does not matter. Canonical JSON bytes are compared without Unicode normalization; canonically equivalent but byte-different path or argument strings fail. Multiple calls fail a positive case. Repeated name/argument pairs count as duplicates even when call IDs differ. Provider errors, HTTP errors, malformed output and truncation fail their cases and never count as abstentions. Abstention additionally requires nonempty textual output without obvious raw function-call framing; empty responses or text-encoded malformed calls cannot pass as refusals.

Both ordinary Store workflows run with the same E4B planner: independent calculations followed by their sum, and two exact scoped file reads followed by a comparison of fresh codes. The specialist passes its normal check in each Store session. The actual bounded arithmetic and file extraction workers execute; guards refuse every other tool or unexpected/repeated read before dispatch. A test-only wrapper around the real native session also rejects unexpected planner output before Store's specialized native handlers can inspect an application; it leaves prompts, schemas and accepted replies unchanged, and any rejection fails qualification. Each workflow requires an accepted parallel pair, verified exact results, an idle finished run, no refused unexpected proposal, and unchanged fixture files. Actual file extraction summaries must equal both file bodies and carry their real receipts. The model answer before the appended `Checked by Relay` evidence footer must contain both fresh codes. File codes are generated once, before inference, and retained identically for both roles.

## Commands

Run alone, after the parent-owned build includes `LocalSpecialistEvaluationTests.swift`. Do not run other native-model tests concurrently. Use an owned output directory separate from the corpus. Supply the already frozen hashes, not new hashes after inspecting results.

```bash
export RELAY_SPECIALIST_EVAL_SUITE_DIR=/path/to/frozen-v2/holdout
export RELAY_SPECIALIST_EVAL_SUITE_SHA256='<frozen test.jsonl SHA-256>'
export RELAY_SPECIALIST_EVAL_SCHEMA_SHA256='<frozen tool-schemas.json SHA-256>'
export RELAY_SPECIALIST_EVAL_OUTPUT_DIR=/path/to/owned-evaluation-output
export RELAY_SPECIALIST_EVAL_PLANNER_PATH="$HOME/Library/Application Support/Relay/Models/gemma-4-E4B-it.litertlm"

export RELAY_SPECIALIST_EVAL_ROLE=A
export RELAY_SPECIALIST_EVAL_PATH=/path/to/gemma-4-E2B-it.litertlm
export RELAY_SPECIALIST_EVAL_BACKEND=gpu
unset RELAY_SPECIALIST_EVAL_PORT RELAY_SPECIALIST_EVAL_MODEL
swift test --skip-build --filter LocalSpecialistEvaluationTests.evaluateFrozenHeldoutProposalsForOneBlindedRole
swift test --skip-build --filter LocalSpecialistEvaluationTests.evaluateOrdinaryStoreWorkflowsForOneBlindedRole

# The candidate server must already be running at its explicitly chosen port.
export RELAY_SPECIALIST_EVAL_ROLE=B
unset RELAY_SPECIALIST_EVAL_PATH RELAY_SPECIALIST_EVAL_BACKEND
export RELAY_SPECIALIST_EVAL_PORT='<owned loopback port>'
export RELAY_SPECIALIST_EVAL_MODEL='<exact candidate model identifier>'
swift test --skip-build --filter LocalSpecialistEvaluationTests.evaluateFrozenHeldoutProposalsForOneBlindedRole
swift test --skip-build --filter LocalSpecialistEvaluationTests.evaluateOrdinaryStoreWorkflowsForOneBlindedRole
```

The server selection is literal `127.0.0.1` only, without authentication, URLs, downloads or process launch. An embedded candidate can instead use `RELAY_SPECIALIST_EVAL_PATH` and `RELAY_SPECIALIST_EVAL_BACKEND=cpu|gpu`.

The ordinary scoring invariants can be run without models or evaluation environment variables:

```bash
swift test --filter SpecialistEvaluationScoringTests
```

An additional offline provenance regression reads the explicitly supplied frozen
v2 corpus, creates a fresh output directory and inert one-byte package files,
and exercises the actual provenance writer without loading a model:

```bash
RELAY_SPECIALIST_PROVENANCE_TEST_SUITE_DIR=/path/to/frozen-v2/holdout \
  swift test --filter SpecialistEvaluationScoringTests
```

It is skipped in ordinary fresh-checkout test runs. Fixture hash labels come
from the frozen declared relative filenames, retaining their original Unicode
bytes. Filesystem enumeration verifies complete one-to-one physical coverage;
its `/tmp` alias spelling or Unicode normalization never supplies report labels.

## Artifacts and interpretation

Each role writes pre-inference criteria and run-provenance files, a separate provider identity file, a startup-check result, per-case JSONL, a proposal summary, and a workflow summary. Run provenance binds source hashes, planner configuration/file stamp, and the actual shared fixture tree. An optional `RELAY_SPECIALIST_EVAL_PROVIDER_ARTIFACT_SHA256` records the operator-supplied served-model fingerprint; the harness does not attest remote server weights from its model identifier. Existing result files are not overwritten. Use a fresh role label or a new owned output directory for an explicit rerun, preserving earlier evidence. Do not selectively retry failed cases or modify admission criteria after seeing results.

Per-case output includes typed calls, bounded raw narration, effective schemas, structured validity, exact success, duplicate count, true abstention, app refusal/defer/rejection and elapsed time. The proposal summary includes counts by tool, failures and median case latency. Provider failures retain their error classification; a strict server may additionally emit response-linked raw-generation traces for malformed replies. The harness does not infer zero calls from those failures.

Case latency covers the real proposal request and app admission; provider-request counts identify any separate raw negative probe. Effective message hashes can be compared across roles. Workflow elapsed time includes ordinary planner/specialist checks and execution. The corpus messages, tool-name menus and expected values match across roles, while embedded E2B uses Relay's native LiteRT schema bridge/protocol and a loopback model uses its server's Chat Completions template. These are measurements of tested app configurations, not byte-identical rendered model templates or an isolated weight comparison. No statistical superiority, GPU-kernel overlap or general-agent claim follows from this small suite. A workflow failure, failed startup check or proposal-gate failure prevents qualification even if another metric improves.
