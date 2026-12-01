#!/usr/bin/env python3
"""Download a pinned, publicly attributed FunctionGemma MLX conversion.

No account token, remote Python implementation, or mutable model revision is used.
Large files are checked against the publisher's LFS SHA256; other files against
their Git blob identities. A local SHA256 inventory accompanies the base.
"""
import argparse
import concurrent.futures
import hashlib
import json
from pathlib import Path
import time
import urllib.request

REPOSITORY = "mlx-community/functiongemma-270m-it-bf16"
REVISION = "bb327a9ad61044e1496a2bee2365a6b6a6684c72"
FILES = {"README.md", "chat_template.jinja", "config.json", "generation_config.json",
         "model.safetensors", "model.safetensors.index.json", "tokenizer.json", "tokenizer_config.json"}
CHUNK = 4 * 1024 * 1024


def sha256(path):
    checksum = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(CHUNK), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--workers", type=int, default=8)
    args = parser.parse_args()
    if not 1 <= args.workers <= 8:
        parser.error("Use between one and eight download workers.")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    manifest_url = f"https://huggingface.co/api/models/{REPOSITORY}/revision/{REVISION}?blobs=true"
    with urllib.request.urlopen(manifest_url, timeout=30) as response:
        metadata = json.load(response)
    if metadata.get("sha") != REVISION or metadata.get("gated") not in (False, None):
        raise ValueError("The pinned public conversion could not be verified; no authentication fallback exists.")
    entries = [entry for entry in metadata["siblings"] if entry["rfilename"] in FILES]
    if len(entries) != len(FILES):
        raise ValueError("The pinned model is missing required files.")
    parts = output / ".download-parts"
    parts.mkdir(exist_ok=True)

    def fetch(task):
        entry, start, end = task
        name = entry["rfilename"]
        destination = parts / (name + f".{start}")
        expected = end - start + 1
        if destination.exists() and destination.stat().st_size == expected:
            return destination
        url = f"https://huggingface.co/{REPOSITORY}/resolve/{REVISION}/{name}"
        for attempt in range(5):
            try:
                request = urllib.request.Request(url, headers={"Range": f"bytes={start}-{end}"})
                with urllib.request.urlopen(request, timeout=45) as response:
                    if entry["size"] > CHUNK and response.headers.get("Content-Range") != f"bytes {start}-{end}/{entry['size']}":
                        raise ValueError("Publisher did not honor the bounded range request.")
                    data = response.read(expected + 1)
                if len(data) != expected:
                    raise ValueError("Incomplete download range.")
                destination.write_bytes(data)
                return destination
            except Exception:
                if attempt == 4:
                    raise
                time.sleep(1)

    tasks = [(entry, start, min(entry["size"] - 1, start + CHUNK - 1))
             for entry in entries for start in range(0, entry["size"], CHUNK)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        for index, future in enumerate(concurrent.futures.as_completed([pool.submit(fetch, task) for task in tasks]), 1):
            future.result()
            print(f"Downloaded range {index}/{len(tasks)}", flush=True)
    inventory = []
    for entry in entries:
        name = entry["rfilename"]
        destination = output / name
        with destination.open("wb") as target:
            for start in range(0, entry["size"], CHUNK):
                target.write((parts / (name + f".{start}")).read_bytes())
        checksum = sha256(destination)
        if "lfs" in entry:
            if checksum != entry["lfs"]["sha256"]:
                raise ValueError(f"Publisher SHA256 mismatch: {name}")
        else:
            content = destination.read_bytes()
            blob = hashlib.sha1(f"blob {len(content)}\0".encode() + content).hexdigest()
            if blob != entry["blobId"]:
                raise ValueError(f"Publisher Git identity mismatch: {name}")
        inventory.append({"file": name, "bytes": entry["size"], "sha256": checksum,
                          "publisher_lfs_sha256": entry.get("lfs", {}).get("sha256"), "git_blob": entry["blobId"]})
    (output / "BASE_PROVENANCE.json").write_text(json.dumps({
        "repository": REPOSITORY, "revision": REVISION, "source": manifest_url,
        "upstream_base": "google/functiongemma-270m-it", "conversion_publisher": "mlx-community",
        "license": "gemma", "files": inventory}, indent=2) + "\n")
    for path in parts.iterdir():
        path.unlink()
    parts.rmdir()
    print("Pinned base and tokenizer verified. No credentials were used.", flush=True)


if __name__ == "__main__":
    main()
