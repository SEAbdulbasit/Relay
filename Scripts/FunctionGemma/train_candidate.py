#!/usr/bin/env python3
"""Train actual MLX LoRA weights using only explicit local train/dev files.

Uses the base's published FunctionGemma template and MLX's assistant-only loss.
The command never opens test/holdout files, executes tools, uploads weights, or
uses a hosted training service. Checkpoints are selected by minimum dev loss.
"""
import argparse
import copy
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path
import shutil
import time
import types


def checksum(path):
    value = hashlib.sha256()
    with path.open("rb") as source:
        for data in iter(lambda: source.read(4 * 1024 * 1024), b""):
            value.update(data)
    return value.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True, type=Path)
    parser.add_argument("--data", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--iters", type=int, default=1200)
    parser.add_argument("--batch-size", type=int, default=2)
    parser.add_argument("--grad-accumulation", type=int, default=2)
    parser.add_argument("--max-seq-length", type=int, default=1024)
    parser.add_argument("--learning-rate", type=float, default=0.0002)
    parser.add_argument("--seed", type=int, default=20261130)
    parser.add_argument("--rank", type=int, default=16)
    parser.add_argument("--save-every", type=int, default=100)
    args = parser.parse_args()
    if args.iters < 2 or args.iters % args.grad_accumulation:
        parser.error("Use a positive complete number of gradient-accumulation groups.")
    base, data, output = args.base.resolve(), args.data.resolve(), args.output.resolve()
    if not (base / "BASE_PROVENANCE.json").is_file():
        parser.error("First run download_base.py to verify the pinned public base.")
    base_provenance = json.loads((base / "BASE_PROVENANCE.json").read_text())
    for entry in base_provenance["files"]:
        path = base / entry["file"]
        if path.parent != base or checksum(path) != entry["sha256"]:
            raise ValueError("The pinned base changed after download verification.")
    if (output / "adapters" / "adapters.safetensors").exists():
        parser.error("Choose a fresh output directory; this command does not silently resume or overwrite a candidate.")
    output.mkdir(parents=True, exist_ok=True)
    os.environ.update({"HF_HOME": str(output / "hf-cache"), "HF_HUB_OFFLINE": "1",
                       "HF_DATASETS_OFFLINE": "1", "HF_HUB_DISABLE_IMPLICIT_TOKEN": "1",
                       "HF_HUB_DISABLE_TELEMETRY": "1", "TOKENIZERS_PARALLELISM": "false",
                       "WANDB_MODE": "disabled"})
    import mlx.core as mx
    import numpy as np
    from mlx.utils import tree_flatten
    from mlx_lm.lora import CONFIG_DEFAULTS, train_model
    from mlx_lm.tuner.callbacks import TrainingCallback
    from mlx_lm.tuner.datasets import CacheDataset, load_dataset
    from mlx_lm.tuner.trainer import evaluate
    from mlx_lm.tokenizer_utils import load as load_tokenizer
    from mlx_lm.utils import load

    mx.set_default_device(mx.gpu)
    mx.set_memory_limit(10 * 1024**3)
    mx.set_cache_limit(512 * 1024**2)
    tokenizer = load_tokenizer(base)
    local_data = output / "training-data"
    local_data.mkdir(exist_ok=True)
    inventory = []
    for split in ["train", "valid"]:
        path = data / (split + ".jsonl")
        rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
        if not rows or len(rows) > 50_000:
            raise ValueError("Expected a bounded, nonempty local training/development split.")
        lengths, target_lengths = [], []
        for row in rows:
            messages = row["messages"]
            if len(messages) < 2 or messages[-1]["role"] != "assistant":
                raise ValueError("Every supervised example must end with an actual assistant target.")
            for call in messages[-1].get("tool_calls", []):
                if not isinstance(call["function"]["arguments"], dict):
                    raise ValueError("FunctionGemma training arguments must be native objects.")
            full = tokenizer.apply_chat_template(messages, tools=row.get("tools"), return_dict=False)
            prefix = tokenizer.apply_chat_template(messages[:-1], tools=row.get("tools"),
                add_generation_prompt=True, return_dict=False)
            if full[:len(prefix)] != prefix or len(full) <= len(prefix):
                raise ValueError("The published template does not provide an exact masked assistant prefix.")
            if len(full) > args.max_seq_length:
                raise ValueError(f"An example has {len(full)} tokens, beyond max_seq_length; refusing silent target truncation.")
            lengths.append(len(full)); target_lengths.append(len(full) - len(prefix))
        # MLX reads {train,valid,test}; only copy these explicitly authorized two.
        # The original corpus can keep its holdout elsewhere without being opened.
        shutil.copyfile(path, local_data / path.name)
        inventory.append({"split": split, "sha256": checksum(path), "rows": len(rows),
                          "maximum_tokens": max(lengths), "minimum_target_tokens": min(target_lengths)})
    config = copy.deepcopy(CONFIG_DEFAULTS)
    config.update({"model": str(base), "train": True, "test": False, "data": str(local_data),
        "adapter_path": str(output / "adapters"), "seed": args.seed, "num_layers": -1,
        "batch_size": args.batch_size, "grad_accumulation_steps": args.grad_accumulation,
        "iters": args.iters, "learning_rate": args.learning_rate, "max_seq_length": args.max_seq_length,
        "steps_per_report": 10, "steps_per_eval": args.save_every, "save_every": args.save_every,
        "val_batches": -1, "mask_prompt": True, "grad_checkpoint": True,
        "lora_parameters": {"rank": args.rank, "scale": 16.0, "dropout": 0.0},
        "report_to": None, "trust_remote_code": False})
    provenance = {"started_unix": time.time(), "base": base_provenance,
        "training_data": inventory, "configuration": config, "device": mx.device_info(),
        "backend": "MLX Metal GPU", "weight_dtype": "bfloat16", "quantization": None,
        "checkpoint_selection": "Minimum complete-development-split assistant loss among learned checkpoints, including final; no holdout access.",
        "planned_microsteps": args.iters, "planned_optimizer_updates": args.iters // args.grad_accumulation,
        "planned_training_examples_seen": args.iters * args.batch_size,
        "versions": {p: importlib.metadata.version(p) for p in ["mlx", "mlx-metal", "mlx-lm", "transformers", "tokenizers"]}}
    (output / "TRAINING_PROVENANCE.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps({"phase": "training", "splits": inventory, "configuration": config}), flush=True)
    np.random.seed(args.seed)
    model, model_tokenizer = load(str(base), trust_remote_code=False)
    namespace = types.SimpleNamespace(**config)
    train_set, valid_set, _ = load_dataset(namespace, model_tokenizer)
    selected = output / "selected-adapter"
    selected.mkdir(exist_ok=True)

    class Reports(TrainingCallback):
        def __init__(self):
            self.events, self.best = [], None

        def on_train_loss_report(self, info):
            self.events.append({"kind": "train", **info})
            self.save()

        def on_val_loss_report(self, info):
            self.events.append({"kind": "dev", **info})
            if info["iteration"] > 0 and math.isfinite(info["val_loss"]) and (self.best is None or info["val_loss"] < self.best["val_loss"]):
                self.best = dict(info)
                mx.save_safetensors(str(selected / "adapters.safetensors"), dict(tree_flatten(model.trainable_parameters())))
                shutil.copyfile(output / "adapters" / "adapter_config.json", selected / "adapter_config.json")
            self.save()

        def save(self):
            (output / "learning-metrics.json").write_text(json.dumps({"events": self.events, "selected": self.best}, indent=2) + "\n")

    reports = Reports()
    train_model(namespace, model, train_set, valid_set, reports)
    final_start = time.monotonic()
    final_loss = evaluate(model, CacheDataset(valid_set), batch_size=args.batch_size,
                          num_batches=-1, max_seq_length=args.max_seq_length)
    reports.on_val_loss_report({"iteration": args.iters, "val_loss": final_loss,
                                "val_time": time.monotonic() - final_start})
    adapter = output / "adapters" / "adapters.safetensors"
    if not adapter.is_file() or adapter.stat().st_size == 0:
        raise RuntimeError("Training did not produce learned adapter weights.")
    if reports.best is None:
        raise RuntimeError("No learned checkpoint had a finite development loss.")
    provenance.update({"finished_unix": time.time(), "adapter_sha256": checksum(adapter),
                       "adapter_bytes": adapter.stat().st_size,
                       "adapter_config_sha256": checksum(output / "adapters" / "adapter_config.json"),
                       "selected_adapter_sha256": checksum(selected / "adapters.safetensors"),
                       "selected_dev_loss": reports.best["val_loss"],
                       "selected_microsteps_seen": reports.best["iteration"],
                       "selected_optimizer_updates": reports.best["iteration"] // args.grad_accumulation,
                       "selected_training_examples_seen": reports.best["iteration"] * args.batch_size,
                       "completed_microsteps": args.iters, "completed_optimizer_updates": args.iters // args.grad_accumulation,
                       "completed_training_examples_seen": args.iters * args.batch_size})
    (output / "TRAINING_PROVENANCE.json").write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps({"phase": "trained", "adapter_sha256": provenance["adapter_sha256"]}), flush=True)


if __name__ == "__main__":
    main()
