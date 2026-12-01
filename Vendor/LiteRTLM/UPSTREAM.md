# LiteRT-LM Swift wrapper provenance

Swift wrapper source from Google AI Edge LiteRT-LM v0.18.1, commit `bda624851d74be34d4e1f7fac1fc4155939539c7`, with the narrowly scoped Relay streaming patch described below.

Upstream: https://github.com/google-ai-edge/LiteRT-LM/tree/v0.18.1/swift

Copyright Google LLC and other upstream authors; Apache-2.0, see LICENSE. Only production top-level Swift files are vendored; tests, examples and Apple Foundation Models adapter are excluded.

The local package manifest is Relay-specific. It uses the original official macOS binary release and original SHA-256 checksum, excluding the unused iOS binary and avoiding a multi-gigabyte all-history repository fetch.

No local model weights are included.

`Sources/LiteRTLM/RelayActionTool.swift` is an original Relay schema-only bridge, not upstream code. It lives in this non-main-isolated module because Swift's property-wrapper tool protocol is incompatible with the application target's default main actor isolation. Twelve upstream production files remain unmodified.

The Relay-owned bridge advertises concrete native schemas for the executor actions and workflow tools plus the harmless capability probe. It does not use an action wrapper or JSON-inside-JSON arguments. A schema-parity regression test compares function names, property names/types and required keys with the executor definitions. All bridge `run()` methods throw; SDK automatic execution remains disabled.

## Local manual-streaming patch (2026-11-29)

`Conversation.swift` now honors `automaticToolCalling: false` in its streaming callback, as the upstream non-streaming method already does. Manual mode forwards text/channel deltas without tool requests, then emits the complete native tool-call message once at the final callback and returns before `handleToolCalls` or recursive inference. Malformed/incomplete calls and duplicate nonempty native call IDs fail the stream rather than partially publishing proposals. This is an original local fix; the same missing streaming guard was still present in the inspected upstream v0.20.0 source:

https://github.com/google-ai-edge/LiteRT-LM/blob/v0.20.0/swift/Conversation.swift

`RelayManualToolStream.swift` is Relay-owned callback reduction code with model-free regression coverage in `Tests/RelayTests/LiteRTManualStreamingTests.swift`. Before final publication it bounds cumulative native JSON to 128 KiB, chunks to 8192 and pending calls to eight; a rejected chunk invalidates the entire pending proposal. The pinned binary, checksum, automatic-execution defaults, per-request conversation lifecycle, and cache policy are unchanged by this patch. Real-model streaming qualification remains an explicit integration test.

Manual streams use a 32-message buffer and fail on overrun. A non-final Swift decode/delivery failure keeps the C callback context retained until the native terminal event; cancellation requests native cancellation. The pinned C implementation marks both errors and end-of-stream as final in `c/conversation.cc:CreateConversationCallback`. Production Relay continues to use the proven non-streaming send path: Swift consumer termination alone is not yet qualified as native terminal drain for the application router's inference lease. No production streaming or KV-retention improvement is claimed.
