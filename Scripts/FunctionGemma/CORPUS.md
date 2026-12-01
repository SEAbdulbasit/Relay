# Synthetic specialist corpus

`corpus_generator.py` builds offline examples for Relay's six current bounded
specialist tools. It reads their actual `MacTools` schemas and the production
specialist prompt fragments. It never reads application inventory, credentials
or personal documents and does not call a provider or execute a tool.

```sh
python3 -m unittest discover -s Scripts/FunctionGemma -p 'test_corpus_generator.py'
python3 Scripts/FunctionGemma/corpus_generator.py --output /tmp/relay-functiongemma-corpus-v2
```

The output must be a new directory. The default seed, source hashes, generator
hash, schema fingerprint, counts and exact file hashes are recorded in
`manifest.json`. Repeating the command against unchanged source and seed yields
identical file bytes. Reviewed changes to tool schemas or specialist prompts
require a new corpus and a new frozen evaluation suite.

`training/train.jsonl` contains 1,800 native HF messages/tools records: 1,440
single calls and 360 abstentions. `training/valid.jsonl` contains 168 records:
144 calls and 24 abstentions. These are the trainer's only inputs. Developer
messages and dictionary-valued function arguments are preserved; the official
FunctionGemma template renders the native control tokens. [Google documents
the native calling format](https://gemma.ai/models/functiongemma/formatting/)
and [task-specific fine-tuning](https://gemma.ai/models/functiongemma/fine-tuning/).

`holdout/test.jsonl` contains 48 canonical evaluation cases: six positives for
each tool and twelve distinct negative families. Its `tool-schemas.json`
sidecar has the exact same schema objects as the root sidecar. Freeze their
hashes before candidate selection, give only train/dev paths to the trainer,
and keep the holdout out of fitting and checkpoint selection. Public arithmetic
qualification expressions `7 + 3`, `9 * 2`, and `10 + 18`, including spacing
variants, are excluded from train/dev.

The generator verifies disjoint model inputs, actual delexicalized positive
wording, IDs, entity families and nonconstant argument objects between splits.
`list_apps` necessarily uses `{}` in every split; its wording remains disjoint.
The heldout includes Unicode, spaces, long numeric identifiers and explicit
abstentions for missing scope, unresolved dependencies, absent apps, declined
actions, quoted instructions and unsupported effects.

Version 2 supersedes version 1 before either fitting or heldout evaluation.
Related positive and negative requests now use the same actual one/two-tool
menus, common developer policy and scope layout. A tool-menu size or an extra
negative-only policy paragraph must not reveal the desired label. Case IDs,
expected labels and fixture metadata are never model inputs. Keep version 1
only as a superseded provenance record; do not train on or evaluate it.

Canonical cases specify `id`, `prompt`, tool-name `tools`, `expected`, `route`,
`developer`, and synthetic context. The evaluator replaces each case's
`scope_prefix` with its own temporary root in prompts, developer text, expected
arguments and fixture metadata. It creates only the listed fixture paths and
grants only `scope_paths`. App names and identifiers are fictional inventory
used for proposal evaluation. Opening those apps is not a corpus operation.

Positive `independent_lane` cases supply one or two schemas, matching Relay's
actual pure proposal lane; app cases use `single_specialist`. `raw_negative`
requires a genuine provider reply: a request stopped before inference cannot
count as model abstention. Component call accuracy measures intent/schema and
literal-argument generalization. It does not show that every heldout wording
passes Store admission, or that a user workflow completed. Store arithmetic
and scoped-file workflows must be qualified separately with real execution
and independent result checks. The frozen release gates and both providers'
latency/fallback/rejection metrics belong in the evaluation report.
