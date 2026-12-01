# Agent capability integration verification — 2026-11-29

Implementation and setup: [Local models, workflow skills and action routing](edge-gallery-integration.md).

The integration was implemented and reviewed across three parallel agents, with serial compilation and final qualification in the current checkout. Existing uncommitted work was retained. The initial run used installed model weights. The onboarding follow-up below also used a compact package fetched into a temporary directory and removed after testing.

## Environment and source identity

- Apple Silicon Mac, 32 GiB unified memory, eight logical CPUs; Swift 6.4 / Xcode 27.
- Base Git revision: `51b518445c06a0ab1ff59e7c23e57efa716aa993`, with working-tree changes.
- Qualification input manifest: `/tmp/relay-edge-gallery-20261129/source-manifest.json`, covering 705 source, test, script, resource and guide inputs. SHA-256: `7f6cd0f605da37bf3cb9ef8663343cc11cad5e479e172f99c31ea004f0ade5e8`.
- All manifest inputs matched after the final full test run. The integration guide subsequently received two prose clarifications about routing heuristics and restart eligibility; compiled inputs were unchanged.

## Automated qualification

The final full command exited successfully:

```bash
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH \
RELAY_LMSTUDIO_LOOPBACK_PROTOCOL_TEST=1 \
RELAY_OPENROUTER_LOOPBACK_PROTOCOL_TEST=1 \
RELAY_CUSTOM_RESPONSES_LOOPBACK_PROTOCOL_TEST=1 \
RELAY_MAIN_MCP_LOOPBACK_PROTOCOL_TEST=1 \
RELAY_CURATED_MCP_LOOPBACK_TEST=1 \
RELAY_MODEL_FEATURE_RENDER_DIR=/tmp/relay-edge-gallery-20261129/renders \
swift test -j 6 --no-parallel
```

The runners reported 2,202 Relay Swift Testing cases across 346 suites, 58 journal cases across ten suites, and 24 XCTest cases, with no failures. Opt-in probes remained explicitly skipped; the log contains 84 skip lines, including a skipped live-probe suite. These summaries do not establish that the skipped live/device/account cases ran.

Coverage includes skill parsing/import and discovery, task-specific tool reachability, specialist admission/cancellation, embedding transport and ranking budgets, curated Notion review/readback and duplicate prevention, and restart checkpoint eligibility. Notion cases use an owned HTTP fixture with fake credentials and independent synthetic readback, never a real account.

```bash
python3 -m unittest discover -s Scripts/Tests -p 'test_*.py'
```

All 22 Python tests passed, including benchmark outcome oracles. `git diff --check` passed.

Logs: `/tmp/relay-edge-gallery-20261129/full-qualified.log` and `python-suite-final.log` in the same directory.

## Actual embedded-model qualification

A separate run enabled the installed `gemma-4-E4B-it.litertlm` package through `RELAY_ACTION_MODEL_TEST_PATH` and `RELAY_LOCAL_WORKFLOW_TEST_MODEL`, then ran:

```bash
swift test -j 6 --no-parallel --filter 'LocalModelTests|CalendarWriteWorkflowTests|TaskRecoveryStoreTests|TaskToolSelectionTests|ActionModelRoutingTests|LocalAgentWorkflowQualificationTests'
```

All 65 reported cases across 12 suites passed. Two actual-model gates established:

- The local specialist returned a schema-valid structured proposal without executing it (12.215 seconds).
- The embedded planner, through the ordinary Store and actual file executor, created one synthetic file in an exclusively granted temporary folder and read back its exact UTF-8 contents (24.906 seconds). The menu was bounded to `write_file` and `read_file`; destination and write count were independently checked.

This demonstrates a bounded workflow without the Codex CLI. It does not qualify arbitrary desktop actions or general model quality. Log: `/tmp/relay-edge-gallery-20261129/native-and-final-regressions.log`.

## Presentation and packaged app

Sixteen offscreen renders cover light/dark appearances, 420/720-point widths and off/checking/ready/unavailable model states using synthetic identifiers. Representative light, dark, narrow and checking states were visually inspected. These render the new native settings components; they are not an interactive end-to-end app session.

```bash
PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH \
RELAY_CODESIGN_IDENTITY=- \
RELAY_BUILD_APP_PATH=/tmp/relay-edge-gallery-20261129/Relay.app \
./Scripts/build-app.sh debug

/usr/bin/codesign --verify --deep --strict /tmp/relay-edge-gallery-20261129/Relay.app
```

Both commands succeeded. The ad-hoc signed development app includes all seven `Skills/*/SKILL.md` resources and no `.litertlm` weights. Its executable SHA-256 is `55d4e5d6a7fca741fabe905f899e989677c2e3f26befa09c22e7eeaf20144c20`. It was not installed over the user's app or launched against their saved state. Packaging log: `/tmp/relay-edge-gallery-20261129/package.log`.

## Remaining qualification

- No real Notion account write was performed.
- No local model servers were available for live multi-model comparison. The 20-workflow scorecard remains explicitly unrun; no performance or competitor advantage is claimed.
- The manual streaming fix remains experimental. Production uses settled non-streaming inference; native callback teardown/draining and retained KV sessions still require qualification.
- Durable restart recovery applies to eligible plain goal-only tasks. Restricted app/window, attachment and quoted-reply contexts retain same-process recovery.

## Optional second model in onboarding

The follow-up onboarding run reported 75 cases across eight suites with no failures. It covered the optional catalog download with a synthetic HTTP response, checksum failure and retry, cancellation, skipping, model identity, and keeping the primary selection. The real-model case used the existing Gemma 4 E4B planner and a temporary, checksum-verified Gemma 4 E2B catalog package. With the planner ready, the onboarding flow verified and checked E2B, then switched to the main model only. The planner stayed selected, ready and loaded throughout. No user preferences were changed by that test. An offscreen test rendered the optional controls in five states at two widths and in both appearances.

The separate `IndependentModelTimingTests` run used the GPU backend on a 32 GB M1 Pro. Two resident engines proposed reads of different fictional files. Each mode ran three pairs after warmup, alternating which mode went first. Relay validated all six proposals in each mode and executed no actions. Medians in seconds were:

| Scheduling | Both requests finished | E4B request | E2B request |
| --- | ---: | ---: | ---: |
| Sequential | 2.97 | 2.03 | 0.94 |
| Overlapping requests | 2.41 | 2.41 | 1.83 |

This experiment measures two independent proposals with warm engines on one Mac under variable background load. It does not measure a full workflow, cold startup, power use or GPU kernel overlap. The production build used in that diagnostic still planned sequentially. See the subsequent parallel inference qualification below. To repeat the diagnostic, set `RELAY_DUAL_MODEL_PRIMARY_PATH` and `RELAY_DUAL_MODEL_SECONDARY_PATH` to two distinct compatible local packages and run `swift test --no-parallel --filter IndependentModelTimingTests` alone. The onboarding check uses `RELAY_ONBOARDING_PLANNER_PATH` and `RELAY_ONBOARDING_E2B_DIR` with `--filter OnboardingActionModelLiveTests`.

## Parallel inference in ordinary chat

The production Store now admits two independent proposals inside a single inference lease. Two separate native-client fixtures hold both requests open at the same time and check that the executor stays idle until the replies settle. The ordinary chat tests also cover a dependent calculation, an invalid proposal, Stop, and two scoped file reads whose distinct verified bodies reach the workspace model for comparison.

On a 32 GiB Apple Silicon Mac, embedded Gemma 4 E4B and E2B passed the real Store arithmetic gate with GPU inference. Ordinary chat accepted one parallel pair for “Calculate 7 + 3 and calculate 9 * 2, then add the results.” The executor verified 10, 18 and 28 in order. A single run from chat submission through completion took 10.13 seconds with both models checked. This measures one workflow under the current machine load. The E2B package matched the catalog SHA-256 `181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c`.

The official Ollama FunctionGemma 270M model (manifest `7c19b650567acfb1bee50d12bb286370e8a54d8877f6a0ecfd01f8c8fdc223bb`) was also exercised on loopback with Ollama 0.40.19. One direct synthetic request returned a valid typed `list_apps({})`. The normal Relay check rejected invalid or incomplete calls from the same checkpoint. Independent probes also showed a numeric value substituted for an expression, repeated calls, and an extra space in a file path. Relay kept the ordinary model available. A separate llama.cpp b12843 probe with the Q8 GGUF at revision `2566ce14aedfc14fdd0de955ba67346425e67126` emitted the native FunctionGemma syntax as assistant text. This server configuration did not produce a dispatchable structured proposal. These observations concern the base checkpoint and the named serving configurations. A Relay-tuned checkpoint needs its own end-to-end qualification. [FunctionGemma documentation](https://gemma.ai/models/functiongemma/formatting/) · [GGUF conversion](https://huggingface.co/ggml-org/functiongemma-270m-it-GGUF)

To repeat the live arithmetic check, set `RELAY_PARALLEL_PLANNER_PATH` and either `RELAY_PARALLEL_SPECIALIST_PATH` for an embedded specialist or both `RELAY_PARALLEL_SPECIALIST_PORT` and `RELAY_PARALLEL_SPECIALIST_MODEL` for a running loopback specialist. Run `swift test --no-parallel --filter RealParallelModelStoreQualificationTests`. All calculator inputs are synthetic.

The final focused run passed 64 tests across ten suites, including the two real-model gates. In the second arithmetic run Relay verified all three calculator outcomes in 9.20 seconds from submission. In the file workflow, both models proposed reads of separate plain-text files in a newly granted test folder. Each contained a different, randomly generated trial code. The executor verified both reads and the planner’s own comparison contained both codes. No other tool was requested. This run took 22.04 seconds. Enable `RELAY_PARALLEL_FILE_QUALIFICATION=1` alongside the model path variables above to repeat it. The temporary model packages and local test servers were removed after qualification.

The full regression run passed. Swift Testing reported 2,257 Relay cases across 356 suites and 58 journal cases across ten suites. XCTest reported 24 cases with zero failures. Optional live gates are run separately with their explicit environment variables. The packaged arm64 development app is ad-hoc signed, passed deep strict code signature verification, and contains all seven workflow resources. Logs for this follow-up are in `/tmp/relay-parallel-actions.qRdEmk/` (`all-final.log`, `final-focused-live.log`, `live-fg.log`, and `package.log`).
