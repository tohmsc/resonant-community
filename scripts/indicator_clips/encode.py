#!/usr/bin/env python3
"""Turn a capture (grid sheets from IndicatorClipCaptureTests) into the indicator clips.

    python3 scripts/indicator_clips/encode.py --capture-dir <dir>
        Slices every `<clip>.<theme>.sheet-NN.png`, writes
        `Sources/Resonant/WebUIBundle/indicators/<clip>.<theme>.gif` (3 cs frames,
        ffmpeg palettegen stats_mode=diff + paletteuse sierra2_4a, diff_mode=rectangle)
        and `<clip>.<theme>.png` posters for Reduce Motion, then writes
        `WebUI/src/indicator-clips.json`.

    python3 scripts/indicator_clips/encode.py --accept
        Re-stamps the manifest's sourceHash without filming, for a change to an
        indicator source that does not change what the clips show.

Normally run through `scripts/indicator_clips/capture.sh`, which films first.
"""

from __future__ import annotations

import argparse
import io
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from PIL import Image


def _pil_image():
    from PIL import Image

    return Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
import clipsource  # noqa: E402

FFMPEG_CANDIDATES = ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "ffmpeg")
# Output density: frames are filmed at 2x; GIFs keep 2x for Retina screens and
# step down only when a clip would break its budget.
SCALES = (2.0, 1.75, 1.5)
GIF_COLORS = (256, 192, 128, 96)
POSTER_COLORS = (256, 128, 64, 32)


def ffmpeg() -> str:
    for candidate in FFMPEG_CANDIDATES:
        found = shutil.which(candidate) or (candidate if Path(candidate).is_file() else None)
        if found:
            return found
    raise SystemExit("ffmpeg not found (brew install ffmpeg)")


def slice_frames(capture: Path, meta: dict) -> list[Image.Image]:
    image_mod = _pil_image()
    base = f"{meta['id']}.{meta['theme']}"
    cw, ch = meta["cellWidth"], meta["cellHeight"]
    cols, rows = meta["columns"], meta["rows"]
    frames: list[Image.Image] = []
    for sheet_index in range(meta["sheets"]):
        sheet = image_mod.open(capture / f"{base}.sheet-{sheet_index:02d}.png").convert("RGB")
        for slot in range(cols * rows):
            if len(frames) == meta["frames"]:
                break
            x, y = (slot % cols) * cw, (slot // cols) * ch
            frames.append(sheet.crop((x, y, x + cw, y + ch)))
    if len(frames) != meta["frames"]:
        raise SystemExit(f"{base}: expected {meta['frames']} frames, sliced {len(frames)}")
    return frames


def resize(frames: list[Image.Image], meta: dict, scale: float) -> list[Image.Image]:
    image_mod = _pil_image()
    size = (round(meta["stageWidth"] * scale), round(meta["stageHeight"] * scale))
    if frames[0].size == size:
        return frames
    return [frame.resize(size, image_mod.Resampling.LANCZOS) for frame in frames]


def encode_poster(frame: Image.Image) -> bytes:
    image_mod = _pil_image()
    best = b""
    for colors in POSTER_COLORS:
        quantized = frame.quantize(
            colors=colors,
            method=image_mod.Quantize.MEDIANCUT,
            dither=image_mod.Dither.FLOYDSTEINBERG,
        )
        buffer = io.BytesIO()
        quantized.save(buffer, format="PNG", optimize=True)
        best = buffer.getvalue()
        if len(best) <= clipsource.POSTER_MAX_BYTES:
            break
    return best


def encode_gif(frames: list[Image.Image], colors: int) -> bytes:
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        for index, frame in enumerate(frames):
            frame.save(tmp_path / f"{index:04d}.png")
        out = tmp_path / "clip.gif"
        graph = (
            f"split[a][b];[a]palettegen=stats_mode=diff:max_colors={colors}[p];"
            "[b][p]paletteuse=dither=sierra2_4a:diff_mode=rectangle"
        )
        subprocess.run(
            [
                ffmpeg(), "-y", "-loglevel", "error",
                "-framerate", f"100/{clipsource.FRAME_DELAY_CS}",
                "-i", str(tmp_path / "%04d.png"),
                "-lavfi", graph,
                "-loop", "0",
                str(out),
            ],
            check=True,
        )
        return out.read_bytes()


def gif_delays_cs(data: bytes) -> set[int]:
    image = _pil_image().open(io.BytesIO(data))
    delays: set[int] = set()
    for index in range(getattr(image, "n_frames", 1)):
        image.seek(index)
        delays.add(round(image.info.get("duration", 0) / 10))
    return delays


def encode_clip(capture: Path, meta: dict, out_dir: Path) -> dict:
    base = f"{meta['id']}.{meta['theme']}"
    source = slice_frames(capture, meta)
    result: dict | None = None
    for scale in SCALES:
        frames = resize(source, meta, scale)
        poster = encode_poster(frames[meta["posterFrame"]])
        gif = b""
        if not meta["posterOnly"]:
            for colors in GIF_COLORS:
                gif = encode_gif(frames, colors)
                if len(gif) <= clipsource.GIF_MAX_BYTES:
                    break
        fits = len(poster) <= clipsource.POSTER_MAX_BYTES and len(gif) <= clipsource.GIF_MAX_BYTES
        result = {"scale": scale, "poster": poster, "gif": gif, "size": frames[0].size}
        if fits:
            break
    assert result is not None
    if len(result["poster"]) > clipsource.POSTER_MAX_BYTES or len(result["gif"]) > clipsource.GIF_MAX_BYTES:
        raise SystemExit(f"{base}: over budget even at {result['scale']}x (gif {len(result['gif'])} B, poster {len(result['poster'])} B)")
    if result["gif"] and gif_delays_cs(result["gif"]) != {clipsource.FRAME_DELAY_CS}:
        raise SystemExit(f"{base}: GIF frame delays {gif_delays_cs(result['gif'])} are not {clipsource.FRAME_DELAY_CS} cs")

    poster_name = f"{base}.png"
    (out_dir / poster_name).write_bytes(result["poster"])
    entry = {
        "poster": poster_name,
        "posterBytes": len(result["poster"]),
        "pixelWidth": result["size"][0],
        "pixelHeight": result["size"][1],
    }
    if result["gif"]:
        gif_name = f"{base}.gif"
        (out_dir / gif_name).write_bytes(result["gif"])
        entry.update({"gif": gif_name, "gifBytes": len(result["gif"]), "frames": meta["frames"]})
    print(f"  {base}: {result['size'][0]}x{result['size'][1]} gif {len(result['gif']) / 1024:.0f} KB, poster {len(result['poster']) / 1024:.0f} KB")
    return entry


def build_manifest(capture: Path, out_dir: Path, previous: dict | None, root: Path = clipsource.REPO_ROOT) -> dict:
    index = json.loads((capture / "scenarios.json").read_text(encoding="utf-8"))
    digest = clipsource.source_hash(root)
    previous_clips = {clip["id"]: clip for clip in (previous or {}).get("clips", [])}
    clips = []
    for scenario in index["clips"]:
        themes: dict[str, dict] = {}
        for theme in clipsource.THEMES:
            meta_path = capture / f"{scenario['id']}.{theme}.json"
            if meta_path.is_file():
                themes[theme] = encode_clip(capture, json.loads(meta_path.read_text(encoding="utf-8")), out_dir)
            elif scenario["id"] in previous_clips and theme in previous_clips[scenario["id"]].get("themes", {}):
                # Not in this capture (a narrowed run): keep what was filmed before.
                themes[theme] = previous_clips[scenario["id"]]["themes"][theme]
        if set(themes) != set(clipsource.THEMES):
            print(f"  {scenario['id']}: not filmed in {sorted(set(clipsource.THEMES) - set(themes))}, left out")
            continue
        clips.append({
            "id": scenario["id"],
            "label": scenario["label"],
            "caption": scenario["caption"],
            "alt": scenario["alt"],
            "labs": scenario["labs"],
            "posterOnly": scenario["posterOnly"],
            "placement": scenario.get("placement", "center"),
            "width": round(scenario["stage"]["width"]),
            "height": round(scenario["stage"]["height"]),
            "durationMs": round(scenario["duration"] * 1000),
            "sourceHash": digest,
            "themes": themes,
        })
    return {
        "frameDelayCs": clipsource.FRAME_DELAY_CS,
        "sourceHash": digest,
        "sourceFiles": list(clipsource.SOURCE_FILES),
        "clips": clips,
        "uncaptured": index.get("uncaptured", {}),
    }


def files_in(manifest: dict) -> set[str]:
    names: set[str] = set()
    for clip in manifest["clips"]:
        for entry in clip["themes"].values():
            names.add(entry["poster"])
            if "gif" in entry:
                names.add(entry["gif"])
    return names


def write_manifest(manifest: dict, path: Path) -> None:
    path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def accept(manifest_path: Path, root: Path = clipsource.REPO_ROOT) -> int:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    digest = clipsource.source_hash(root)
    manifest["sourceHash"] = digest
    manifest["sourceFiles"] = list(clipsource.SOURCE_FILES)
    for clip in manifest["clips"]:
        clip["sourceHash"] = digest
    write_manifest(manifest, manifest_path)
    print(f"Accepted the clips as current for sourceHash {digest[:12]}.")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--capture-dir", type=Path, help="directory IndicatorClipCaptureTests wrote")
    parser.add_argument("--accept", action="store_true", help="re-stamp sourceHash without filming")
    parser.add_argument("--root", type=Path, default=clipsource.REPO_ROOT)
    args = parser.parse_args(argv)

    root = args.root.resolve()
    manifest_path = root / clipsource.MANIFEST
    if args.accept:
        return accept(manifest_path, root)
    if not args.capture_dir:
        parser.error("--capture-dir is required (or --accept)")

    out_dir = root / clipsource.INDICATORS_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    previous = json.loads(manifest_path.read_text(encoding="utf-8")) if manifest_path.is_file() else None
    manifest = build_manifest(args.capture_dir.resolve(), out_dir, previous, root)

    keep = files_in(manifest)
    for stale in out_dir.iterdir():
        if stale.is_file() and stale.name not in keep:
            stale.unlink()
    total = sum((out_dir / name).stat().st_size for name in keep)
    if total > clipsource.TOTAL_MAX_BYTES:
        raise SystemExit(f"indicators/ is {total / 1024 / 1024:.2f} MB, over the {clipsource.TOTAL_MAX_BYTES / 1024 / 1024:.0f} MB budget")
    write_manifest(manifest, manifest_path)
    print(f"{len(manifest['clips'])} clips, {len(keep)} files, {total / 1024 / 1024:.2f} MB -> {clipsource.INDICATORS_DIR}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
