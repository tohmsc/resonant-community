#!/usr/bin/env python3
"""Regenerate the pinned model manifests in Sources/Resonant/Models/.

Run after bumping FluidAudio if its required Parakeet v3 files change, or to
re-pin the vendored Qwen3-ASR model. Pins each HuggingFace repo to its current
commit and records each required file's size and SHA-256, so installs are
resumable, verifiable, and immune to upstream edits of `main`.

The app asks the R2 mirror for these files before HuggingFace. After a new pin,
copy its files there with `scripts/mirror_models.py sync`. release.sh also runs
it, so a release cannot ship a pin the mirror lacks.

Usage: generate_model_manifest.py [parakeetV3|qwen3AsrF32|cohereTranscribe2Nano|cohereTranscribe2Large|cohereTranscribe2NanoANE ...]  (default: all)
"""
import hashlib
import json
import pathlib
import posixpath
import re
import sys
import urllib.request

MODELS_DIR = pathlib.Path(__file__).resolve().parent.parent / "Sources/Resonant/Models"
HEADERS = {"User-Agent": "resonant-manifest/1.0"}

MANIFESTS = {
    "parakeetV3": {
        "repo": "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        # Mirrors FluidAudio's ModelNames.ASR.requiredModelsV3(precision: .int8).
        "required": {"Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc"},
        # Root-level tokenizer/config files.
        "root_files": lambda name: name.endswith((".json", ".txt")),
        "output": MODELS_DIR / "ParakeetV3Manifest.swift",
    },
    "qwen3AsrF32": {
        "repo": "FluidInference/qwen3-asr-0.6b-coreml",
        # Mirrors Qwen3AsrModels.Files (vendored from FluidAudio 0.14.8).
        "required": {
            "f32/qwen3_asr_audio_encoder_v2.mlmodelc",
            "f32/qwen3_asr_decoder_stateful.mlmodelc",
            "f32/qwen3_asr_embeddings.bin",
            "f32/vocab.json",
        },
        "root_files": lambda name: False,
        "output": MODELS_DIR / "Qwen3AsrManifest.swift",
    },
    "cohereTranscribe2Nano": {
        "repo": "handy-computer/cohere-transcribe-2.0-nano-gguf",
        "required": {"cohere-transcribe-2.0-nano-Q8_0.gguf"},
        "root_files": lambda name: False,
        "output": MODELS_DIR / "CohereTranscribe2NanoManifest.swift",
    },
    "cohereTranscribe2Large": {
        "repo": "handy-computer/cohere-transcribe-2.0-gguf",
        "required": {"cohere-transcribe-2.0-Q8_0.gguf"},
        "root_files": lambda name: False,
        "output": MODELS_DIR / "CohereTranscribe2LargeManifest.swift",
    },
    "cohereTranscribe2NanoANE": {
        "repo": "FluidInference/cohere-transcribe-2.0-nano-coreml",
        # Mirrors FluidAudio 0.18.7 ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps
        # (x*x ANE encoder_v3 + decoder_v4 + 10 ms word-timestamp alignment head + vocab).
        "required": {
            "q8/cohere_encoder_v3.mlmodelc",
            "q8/cohere_decoder_cache_external_v4.mlmodelc",
            "q8/cohere_alignment_head.mlmodelc",
            "q8/vocab.json",
            "q8/alignment_tokenizer.json",
        },
        "root_files": lambda name: False,
        "output": MODELS_DIR / "CohereTranscribe2NanoANEManifest.swift",
    },
}

_REVISION_RE = re.compile(r"^[0-9a-f]{40}$")
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def validate_manifest_entry(path, size, digest):
    if not path or path.startswith("/") or "\\" in path or any(ord(ch) < 32 or ch == '"' for ch in path):
        raise ValueError(f"Unsafe manifest path: {path!r}")
    normalized = posixpath.normpath(path)
    if normalized != path or normalized.startswith("..") or "/../" in f"/{normalized}/":
        raise ValueError(f"Non-canonical manifest path: {path!r}")
    if not isinstance(size, int) or size <= 0:
        raise ValueError(f"Invalid size for {path}: {size!r}")
    if not isinstance(digest, str) or not _SHA256_RE.match(digest):
        raise ValueError(f"Invalid sha256 for {path}: {digest!r}")


def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers=HEADERS), timeout=60)


def is_required(path, required):
    return any(path == r or path.startswith(r + "/") for r in required)


def is_ancestor(path, required):
    return any(r.startswith(path + "/") for r in required)


def generate(name, spec):
    repo, required = spec["repo"], spec["required"]
    revision = json.load(get(f"https://huggingface.co/api/models/{repo}"))["sha"]
    if not _REVISION_RE.match(revision):
        raise ValueError(f"Invalid revision for {repo}: {revision!r}")
    files = []

    def walk(path):
        suffix = f"/{path}" if path else ""
        for item in json.load(get(f"https://huggingface.co/api/models/{repo}/tree/{revision}{suffix}")):
            item_path = item["path"]
            if item["type"] == "directory":
                if is_required(item_path, required) or is_ancestor(item_path, required):
                    walk(item_path)
            elif is_required(item_path, required) or ("/" not in item_path and spec["root_files"](item_path)):
                files.append(item)

    walk("")
    entries = []
    for item in sorted(files, key=lambda i: i["path"]):
        digest = item.get("lfs", {}).get("oid")
        if digest is None:  # small git-tracked file: hash the content itself
            data = get(f"https://huggingface.co/{repo}/resolve/{revision}/{item['path']}").read()
            assert len(data) == item["size"], item["path"]
            digest = hashlib.sha256(data).hexdigest()
        entries.append((item["path"], item["size"], digest))

    lines = [
        "// Generated by scripts/generate_model_manifest.py — do not edit by hand.",
        "",
        "extension ModelFileManifest {",
        f"    static let {name} = ModelFileManifest(",
        f'        repo: "{repo}",',
        f'        revision: "{revision}",',
        "        files: [",
    ]
    for path, size, digest in entries:
        validate_manifest_entry(path, size, digest)
        lines.append(f'            .init(path: "{path}", size: {size}, sha256: "{digest}"),')
    lines += ["        ]", "    )", "}", ""]
    spec["output"].write_text("\n".join(lines))
    print(f"{name}: {len(entries)} files, {sum(e[1] for e in entries)} bytes @ {revision}")


def main():
    for name in sys.argv[1:] or MANIFESTS:
        generate(name, MANIFESTS[name])
    print("Next: python3 scripts/mirror_models.py sync")


if __name__ == "__main__":
    main()
