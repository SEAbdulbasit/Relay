# Local models, workflow skills and action routing

Relay keeps its own executor, scope checks, review UI and result receipts. Google AI Edge Gallery is a reference for modular workflows and local inference; running the Gallery app is not a dependency. Relay already embeds Google's LiteRT-LM Swift runtime.

## Choose models without a CLI

Settings → AI Models continues to offer embedded `.litertlm` packages, a literal-loopback compatible server, OpenRouter and a compatible Responses API endpoint. The local server panel includes presets for LM Studio (1234), LiteRT-LM (9379) and Ollama (11434). Start that server separately, bind it to `127.0.0.1`, choose an explicit model and run its tool capability check. A discovered identifier does not establish that a model is loaded or supports tools/images.

In onboarding, open **AI Engine → Separate action model**. Choose a Gemma package that differs from the main model, download it or use the installed copy, and select **Check & use**. Under **Other model options**, you can import a compatible `.litertlm` file or enter a running local server’s port and model identifier. Relay verifies catalog downloads against their published size and checksum. For a local server it connects to `127.0.0.1` when you choose **Check & use**. The check asks for a synthetic `list_apps` proposal without executing it. Choose **Use main model only** or continue past the optional section to finish with a single model on a new installation. You can add the second model later in **Settings → AI Models**.

**Settings → AI Models → Separate model for simple actions** also supports a model served on loopback. Relay remembers the choice and requires a fresh check after relaunch. Two embedded models can stay in memory together. Disabling or replacing the specialist releases its embedded runtime.

## When the two models work together

In a fresh ordinary chat, a request such as “Calculate 7 + 3 and calculate 9 * 2, then add the results” gives the workspace model the first expression and the checked action model the second. Each receives one tool schema. Relay waits for both proposals, checks the tool names and arguments against the request, and records **Parallel inference** in Activity when it accepts the pair. The ordinary executor runs the tools in request order. The workspace model receives both tool results before planning the sum.

Other eligible requests include two reads of distinct files in granted folders, two literal filename searches, and certain combinations with folder or installed-app listings. “Read /granted/a.txt and /granted/b.txt, then compare them” qualifies when both files are in scope. Requests with earlier conversation history, writes, ambiguous references, or instructions that depend on the first result use ordinary planning. Codex and Claude CLI sessions also keep their existing sequential planning path. If either proposal fails validation, Relay discards both and lets the workspace model handle the original request. Selecting one model or skipping the specialist during onboarding uses the ordinary single-model path.

The specialist also handles eligible single-turn app launches, file lookups and arithmetic requests. Existing provider and source permissions govern what each model can see. All tool execution uses Relay’s usual scope checks, reviews and receipts. Two resident embedded models share unified memory, and overlap can increase latency for either individual request.

The Relay-tuned FunctionGemma 270M checkpoint failed **Check & use** and returned the exact tool and arguments on 7 of 36 held-out requests. It did not qualify for onboarding. With E4B as the main model, E2B returned 35 exact calls and completed both the arithmetic and scoped-file workflows. E2B correctly declined only 2 of 12 requests that required abstention. Relay retains its checks on every proposed tool call. [Full in-app comparison](functiongemma-specialist-qualification.md)

## Workflow skills and tool discovery

The ordinary planner now selects task-relevant schemas. `discover_tools` searches current tools and workflows; `query: all` exposes the full currently available catalog. Discovery never creates grants or registers code. Prior accepted calls keep relevant follow-up tools reachable. Unknown objectives retain the broader catalog.

`load_skill` loads bounded instructions for one task and selects only the skill's currently available tools. Seven bundled workflows cover browser research, calendar planning, file organization, Mail drafts, meeting briefs, native app tasks and document writing.

Settings → AI Models → **Workflow skills** shows bundled/imported instructions and imports a selected declarative `SKILL.md`. Existing installed skills are never overwritten by import. Local skill files live in `~/Library/Application Support/Relay/Skills/<name>/SKILL.md`; reload the list after editing them. The catalog reads at most 16 immediate local skill folders, rejects links and executable metadata, and limits each file to 8 KiB and its instructions to 4,000 UTF-8 bytes. Loaded instructions are included in requests to the selected workspace model.

Example:

```markdown
---
name: invoice-review
description: Check an explicitly selected invoice and preserve its identifiers.
tools: [read_file, calculate]
triggers: [invoice]
---
Read only the granted document. Preserve invoice numbers exactly. Use the calculator for totals and explain missing evidence.
```

Metadata uses the simple unquoted format above. Gallery skills containing JavaScript, mobile intents or additional frontmatter need adaptation. Relay imports guidance, never executable scripts. The ordinary executor remains the authority for tool availability and reviews.

## Local retrieval and measured model choices

Knowledge → **Search by meaning** supports Apple's sentence model or an explicitly prepared loopback embedding model. A synthetic probe checks vectors before source passages are sent. Scoped sources are revalidated around embedding requests; vectors remain in memory. Failures leave keyword search available. Passage selection now considers later query matches and distributed portions of long documents under the existing source/chunk budget; partial coverage is disclosed.

See [model-workflow-benchmarks.md](model-workflow-benchmarks.md) for the scorecard runner, hardware/memory reporting and synthetic workflow oracles. Its default generates an unrun report without model requests. Live local and remote evaluations require separate flags. The harness measures planning against synthetic state; packaged-app and real-account workflow acceptance remain separate.

## Connector actions and recovery

Main-agent MCP retains reviewed bounded reads. Its first curated write workflow is a plain Notion page comment through the pinned official OAuth connection, with a reviewed page/account target, exact comment review, a one-use attempted-effect record and separate comment readback. Missing identity, changed schemas or unknown response shapes refuse or remain unverified. There is no generic remote write passthrough. A local model calling a remote tool still sends that tool's arguments to the service.

Multi-agent scheduling snapshots persist task/step metadata separately from approvals and executable actions. Eligible plain goal-only tasks support an explicit Continue after restart, which revalidates journal/thread ownership and current configuration, obtains fresh source scope and reconciles the interrupted or last completed step before continuing. Tasks with selected app/window restrictions, attachments or quoted replies retain same-process recovery. Storage failures block dispatch; saving a checkpoint again does not replay an action. Changed goals and deleted/reset conversations invalidate old scheduling entries.

## Verification boundaries

Tests cover tool discovery, skill parsing/import, specialist admission/cancellation, scoped embeddings, curated connector protocol fixtures and durable checkpoint restoration. Offscreen settings renders use synthetic model identifiers and bundled workflow text. Real model capability checks and external-account actions are reported separately from fixtures. Added functionality alone establishes no model-quality or competitor-performance advantage.

See the [2026-11-29 verification record](verification-2026-11-29-agent-capabilities.md) for final suite results, actual embedded-model file read/write qualification and development-app packaging checks.

The pinned LiteRT-LM wrapper has a documented experimental fix for manual streaming: it returns complete proposals before the SDK automatic-execution branch. Callback reduction bounds text, channels and complete tool calls. Production inference remains on the settled non-streaming API while native callback teardown and lease draining receive separate qualification. Conversations still replay validated history per request; native KV-cache retention remains disabled because native call identities need application repair.

References: [Gallery skills](https://github.com/google-ai-edge/gallery/blob/main/skills/README.md), [Gallery MCP constraints](https://github.com/google-ai-edge/gallery/blob/main/mcp/README.md), [LiteRT-LM local server](https://developers.google.com/edge/litert-lm/cli/openai_server), [FunctionGemma limitations](https://ai.google.dev/gemma/docs/functiongemma/formatting-and-best-practices).
