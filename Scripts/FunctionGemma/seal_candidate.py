#!/usr/bin/env python3
"""Create a local, self-contained learned candidate bundle before scored eval."""
import argparse
import gzip
import json
from pathlib import Path
import shutil
import tarfile

from serve_candidate import artifact_identity, file_digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--run", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--diagnostics", type=Path, help="Optional pre-holdout synthetic development diagnostics.")
    args = parser.parse_args()
    model, run, output = args.model.resolve(strict=True), args.run.resolve(strict=True), args.output.resolve()
    record = json.loads((run / "TRAINING_PROVENANCE.json").read_text())
    selected = run / "selected-adapter"
    if file_digest(selected / "adapters.safetensors") != record["selected_adapter_sha256"]:
        raise ValueError("The selected learned adapter does not match its training record.")
    if output.exists():
        parser.error("Choose a fresh bundle path; sealed candidates are immutable.")
    output.mkdir(parents=True)
    shutil.copytree(model, output / "model", ignore=shutil.ignore_patterns(".cache", "__pycache__", ".download-parts"))
    shutil.copytree(selected, output / "selected-adapter")
    shutil.copytree(run / "training-data", output / "training-data")
    shutil.copyfile(run / "TRAINING_PROVENANCE.json", output / "TRAINING_PROVENANCE.json")
    shutil.copyfile(run / "learning-metrics.json", output / "learning-metrics.json")
    development = None
    if args.diagnostics:
        shutil.copytree(args.diagnostics.resolve(strict=True), output / "development-diagnostics")
        summary = output / "development-diagnostics" / "development-protocol-check.json"
        if summary.is_file():
            development = json.loads(summary.read_text())
    source = Path(__file__).resolve().parent
    scripts = output / "scripts"
    scripts.mkdir()
    for name in ["download_base.py", "train_candidate.py", "serve_candidate.py", "strict_function_format.py", "prompt_format.py",
                 "seal_candidate.py", "smoke_candidate.py", "requirements.lock", "TRAINING.md", "CORPUS.md", "LICENSE.GEMMA.txt"]:
        shutil.copyfile(source / name, scripts / name)
    identity, artifact_sha = artifact_identity(output / "model")
    model_id = "relay-functiongemma-" + artifact_sha[:16]
    provenance = {"artifact_sha256": artifact_sha, "model_id": model_id, "format": "mlx",
        "base": record["base"], "weight_precision": "bf16", "quantization": None,
        "selected_adapter_sha256": record["selected_adapter_sha256"],
        "selected_dev_loss": record["selected_dev_loss"],
        "selected_microsteps_seen": record["selected_microsteps_seen"],
        "selected_optimizer_updates": record["selected_optimizer_updates"],
        "selected_examples_applied_to_optimizer_updates": record["selected_optimizer_updates"]
            * record["configuration"]["grad_accumulation_steps"] * record["configuration"]["batch_size"],
        "corpus_generator_source": "Scripts/FunctionGemma/corpus_generator.py",
        "corpus_generator_sha256": file_digest(source / "corpus_generator.py"),
        "training_provenance_sha256": file_digest(output / "TRAINING_PROVENANCE.json"),
        "public_development_capability_passed": development.get("passed") if development else None,
        "model_files": identity, "qualification": "Unscored frozen candidate; task accuracy is not implied by its capability check."}
    (output / "model" / "MODEL_PROVENANCE.json").write_text(json.dumps(provenance, indent=2) + "\n")
    (output / "GEMMA_NOTICE.txt").write_text(
        "Gemma is provided under and subject to the Gemma Terms of Use found at ai.google.dev/gemma/terms\n"
        "This is a locally learned LoRA adaptation of mlx-community/functiongemma-270m-it-bf16, attributed to google/functiongemma-270m-it.\n"
        "The fused weights are modified from that public base and are not a new Google checkpoint. No external publication is performed by these scripts.\n")
    launcher = output / "serve.sh"
    launcher.write_text('#!/bin/sh\nset -eu\nRELAY_FG_BUNDLE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)\n'
        'exec "${RELAY_FG_PYTHON:-python3}" "$RELAY_FG_BUNDLE/scripts/serve_candidate.py" '
        '--model "$RELAY_FG_BUNDLE/model" --host 127.0.0.1 --port "${RELAY_FG_PORT:-8765}" '
        '--device "${RELAY_FG_DEVICE:-gpu}" "$@"\n')
    launcher.chmod(0o755)
    (output / "serving-config.json").write_text(json.dumps({
        "model_id": model_id, "artifact_sha256": artifact_sha,
        "host": "127.0.0.1", "default_port": 8765, "device": "gpu", "raw_traces_default": False,
        "temperature_default": 0.15, "top_k": 64, "top_p": 0.95, "maximum_output_tokens": 1536,
        "native_response_stop": "<start_function_response>", "native_text_stop": "<end_of_turn>",
        "prompt_translation": "Coalesce consecutive leading system/developer instructions with two newlines.",
        "qualification_protocol": "Same portable serve.sh command; synthetic traces explicitly opt in with --trace-dir."}, indent=2) + "\n")
    (output / "README.md").write_text(
        "# Frozen local FunctionGemma candidate\n\n"
        f"Model ID: `{model_id}`\n\nArtifact SHA256: `{artifact_sha}`\n\n"
        "Contains actual fused learned MLX BF16 weights, selected LoRA adapter, native tokenizer/template, local train/dev data, source and pinned runtime dependencies.\n\n"
        "Install Python 3.12 and create an isolated environment, then install `scripts/requirements.lock`. No source checkout or original temporary paths are required to serve these fused weights.\n\n"
        "```sh\npython3.12 -m venv ./venv\n./venv/bin/python -m pip install -r scripts/requirements.lock\n"
        "RELAY_FG_PYTHON=./venv/bin/python RELAY_FG_PORT=8765 ./serve.sh\n```\n\n"
        "Use `http://127.0.0.1:8765/v1` and the model ID above in Relay's optional Action model local-server setup, then normal Check & use. Keep the workspace planner selected for broader reasoning and result summaries. Native runtime is MLX Metal GPU; no tool is executed by this server.\n\n"
        "Raw traces are off by default. Synthetic qualification can explicitly add `--trace-dir /absolute/local/path`. `/v1/models` reports the actual artifact and provenance SHA256.\n\n"
        "This frozen bundle has not yet passed the separate scored holdout. It is not qualified for automatic app actions. See the recorded public development capability outcome, development diagnostics, `scripts/TRAINING.md` and provenance for reproduction and license attribution.\n")
    inventory = [{"file": path.relative_to(output).as_posix(), "bytes": path.stat().st_size, "sha256": file_digest(path)}
                 for path in sorted(output.rglob("*")) if path.is_file()]
    manifest = {"artifact_sha256": artifact_sha, "model_id": model_id,
                "serving_source_sha256": file_digest(scripts / "serve_candidate.py"),
                "strict_parser_sha256": file_digest(scripts / "strict_function_format.py"),
                "prompt_translation_sha256": file_digest(scripts / "prompt_format.py"),
                "files": inventory}
    (output / "CANDIDATE_MANIFEST.json").write_text(json.dumps(manifest, indent=2) + "\n")
    if args.archive:
        archive = args.archive.resolve()
        archive.parent.mkdir(parents=True, exist_ok=True)
        if archive.exists():
            raise ValueError("Refusing to replace an existing candidate archive.")
        with archive.open("wb") as target, gzip.GzipFile(fileobj=target, mode="wb", filename="", mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w") as tar:
                for path in sorted(output.rglob("*")):
                    if path.is_file():
                        info = tar.gettarinfo(str(path), arcname=output.name + "/" + path.relative_to(output).as_posix())
                        info.uid = info.gid = info.mtime = 0
                        info.uname = info.gname = ""
                        with path.open("rb") as content:
                            tar.addfile(info, content)
        print(json.dumps({"archive": str(archive), "sha256": file_digest(archive)}), flush=True)
    print(json.dumps({"bundle": str(output), "model_id": model_id, "artifact_sha256": artifact_sha}), flush=True)


if __name__ == "__main__":
    main()
