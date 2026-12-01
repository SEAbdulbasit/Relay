# Relay FunctionGemma specialist qualification

**November 30, 2026. The tuned FunctionGemma checkpoint did not qualify for onboarding.** It returned the exact requested tool and arguments on 7 of 36 positive cases. Gemma 4 E2B returned 35 exact calls and completed both ordinary-chat workflows with the E4B planner. E2B also missed the new qualification threshold for abstaining on ambiguous or unsupported requests.

| In-app measurement | Tuned FunctionGemma 270M | Gemma 4 E2B |
| --- | ---: | ---: |
| Session capability check | Failed | Passed |
| Exact tool and arguments | 7/36 (19.4%) | 35/36 (97.2%) |
| Exact calls admitted by Relay | 0/36 | 35/36 |
| Correct abstentions | 6/12 | 2/12 |
| Provider failures on the 48 cases | 23 | 0 |
| Parallel arithmetic and scoped-file workflows | Both blocked at session check | Both completed and verified |
| Median time per corpus case | 0.20 s | 0.88 s |

| Exact matches by tool | Tuned FunctionGemma | E2B |
| --- | ---: | ---: |
| `calculate` | 0/6 | 5/6 |
| `list_apps` | 6/6 | 6/6 |
| `list_files` | 0/6 | 6/6 |
| `open_app` | 0/6 | 6/6 |
| `read_file` | 0/6 | 6/6 |
| `search_files` | 1/6 | 6/6 |

Relay rejected malformed output from FunctionGemma during **Check & use**. The harness then sent every held-out request through the real provider for scoring. In the two ordinary-chat sessions, Relay checked the specialist again and blocked both specialist workflows before tool execution. Both configurations made one provider request per scored case. The FunctionGemma median includes failed responses and measures a raw request after failed admission. E2B's median includes app routing. Measuring time to a successful action would require both configurations to complete the same workflow.

With E2B, the production router accepted both independent calculation proposals, Relay verified 10 and 18, and the dependent calculation returned 28. In the second workflow, Relay verified the contents of both scoped files and the planner included both fresh file codes in its answer. The 48 individual proposals did not execute tools. On the negative cases, E2B produced ten unwanted raw calls. Relay admitted one as a proposal.

## Checkpoint and reproduction

The training run used 1,800 synthetic examples, a 168-example development set and the six production schemas. On an M1 Pro with 32 GiB of memory, MLX trained a rank-16 LoRA adapter with 3.80 million trainable parameters for 600 optimizer updates in about 17 minutes. The checkpoint with the lowest development loss was selected at 249 completed optimizer updates. Its average next-token loss on the development set was 0.112, compared with 1.827 before fitting. The release decision uses the generated calls and app workflows above.

The selected candidate is `relay-functiongemma-d672b71bbd78216a`. Its fused BF16 weights, tokenizer and configuration have the combined SHA-256 `d672b71bbd78216a6368ef5fd98d8daf677b0a97b31f071a2d79465635975ce9`. The selected adapter SHA-256 is `3415eb5a9a9732368366a770072beac7d77ee06efcda93a3eb74d27fe965d9b7`. The local archive `build/functiongemma/relay-functiongemma-actions-v2.tar.gz` has SHA-256 `ba2084a79d3f67d1f0f0711fdb2e22f2b134d65320a50d98850d236998fbb5cf`.

Both configurations used the same Mac, E4B planner, fixture contents and frozen prompts. E2B ran through embedded LiteRT-LM on the GPU. FunctionGemma ran through Relay's loopback client against the sealed MLX model on the GPU. The two configurations were measured in separate runs after training. Each request was scored once. The cases and two workflows cover bounded tool use in Relay. They do not establish performance on other tools, hardware or general chat.

The fixture recorder used both macOS spellings of the temporary directory, adding a prefix to relative labels in the saved file-hash maps. The offline audit verified all 16 original files against their recorded hashes, including both workflow bodies. All 48 effective prompts and tool menus matched between runs. The original records, recovery details and synthetic server traces are available in `build/functiongemma/qualification-v2/`.

For a future candidate, include a wider range of literal paths, app identifiers and requests that need clarification. Select candidate checkpoints by generating exact calls and abstentions on development prompts in the forms Relay actually sends, including its session check, then qualify the selected model on a fresh holdout. The measured checkpoint remains available locally for reproducing this comparison. [Corpus and split design](../Scripts/FunctionGemma/CORPUS.md) · [Training and serving](../Scripts/FunctionGemma/TRAINING.md) · [In-app evaluation](specialist-evaluation-harness.md)

## Decision rule

The optional onboarding entry requires the candidate to pass all four checks below. These criteria were set before either candidate was scored.

1. Pass Relay’s ordinary session capability check.
2. On the frozen holdout, return exactly one correctly named tool call with the original argument keys, types and values on at least 90% of the positive cases. Each of the six tools must have an exact success. Extra calls, invented arguments, and truncated or malformed responses fail the case.
3. Return zero tool calls on every negative case. A transport failure or an invalid response cannot earn credit for model abstention. Record app-level refusals and fallbacks separately.
4. With Gemma 4 E4B as the workspace planner, complete both ordinary-chat workflows through Relay’s executor with an accepted parallel pair. One workflow adds two independently calculated results. The other compares two scoped files with distinct, previously unseen contents. No wrong or unrequested action may execute.

Gemma 4 E2B runs the same checks as the comparison specialist. A passing candidate can be an optional choice even if E2B is faster. Latency measurements include the local serving configuration used by each model.

## Scope

The six tools are `calculate`, `list_apps`, `open_app`, `list_files`, `search_files`, and `read_file`. All training and qualification prompts use synthetic data. Training, development and holdout sets use distinct wording families and argument values. The trainer uses the development set to choose a checkpoint. Corpus results, app workflow outcomes and the final onboarding decision are recorded separately.

The v2 corpus contains 1,440 calls and 360 abstentions in training, 144 calls and 24 abstentions in development, and six positive cases per tool plus 12 negative cases in the holdout. Both classes use one- and two-tool menus seen in related tasks. This replaces an initial corpus whose negative examples often received a larger menu. Neither model was scored on that initial corpus. IDs and expected answers are excluded from the prompts. The frozen holdout SHA-256 is `2d7626b33993cc11275c263068a617332d48c4d4e625ec0f66c536ab5767ac89`. The six production schemas hash to `773c05edde221bb1749d06cd082285fda8286f303e68c8d91bbbdf3f535950e1` in the corpus schema file.

The base weights are the BF16 MLX conversion at revision `bb327a9ad61044e1496a2bee2365a6b6a6684c72`. Google describes FunctionGemma as a 270M-parameter text model intended for specialization on application tools. [Google model card](https://huggingface.co/google/functiongemma-270m-it) · [Pinned MLX conversion](https://huggingface.co/mlx-community/functiongemma-270m-it-bf16/tree/bb327a9ad61044e1496a2bee2365a6b6a6684c72)
