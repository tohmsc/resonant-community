"""What the indicator clips are filmed from, and the budgets they must fit.

Shared by `encode.py` (which stamps the manifest) and
`scripts/check_repo_invariants.py` (which checks it), so both agree.
"""

from __future__ import annotations

import hashlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent

# The Swift views the clips film, and the scenes that drive them. Editing any
# of these makes the manifest's sourceHash stale: re-run capture.sh, or, for a
# change that does not alter what the clips show, `encode.py --accept`.
SOURCE_FILES = (
    "Sources/Resonant/Notch/BottomDictationPill.swift",
    "Sources/Resonant/Notch/GlassDictationPill.swift",
    "Sources/Resonant/Notch/GlassPillStates.swift",
    "Sources/Resonant/Notch/GlassOrbMetalView.swift",
    "Sources/Resonant/Notch/MicroDictationIndicatorViews.swift",
    "Sources/Resonant/Notch/MicroIndicatorSupport.swift",
    "Sources/Resonant/Notch/NotchContentView.swift",
    "Sources/Resonant/Notch/NotchShape.swift",
    "Sources/Resonant/Notch/OriginalNotchVisuals.swift",
    "Sources/Resonant/App/MenuBarMicroGlyphView.swift",
    "Tests/ResonantTests/IndicatorCapture/IndicatorClipScenarios.swift",
    "Tests/ResonantTests/IndicatorCapture/IndicatorClipCaptureTests.swift",
)

INDICATORS_DIR = "Sources/Resonant/WebUIBundle/indicators"
MANIFEST = "WebUI/src/indicator-clips.json"
BUNDLE_INDEX = "Sources/Resonant/WebUIBundle/index.html"

GIF_MAX_BYTES = 350 * 1024
POSTER_MAX_BYTES = 40 * 1024
TOTAL_MAX_BYTES = 5 * 1024 * 1024
FRAME_DELAY_CS = 3
THEMES = ("dark", "light")


def source_hash(root: Path = REPO_ROOT, files: tuple[str, ...] = SOURCE_FILES) -> str:
    """sha256 over each source's path and bytes, in a fixed order. A missing file hashes as empty.

    CRLF is folded to LF first, so a Windows checkout with `core.autocrlf=true`
    hashes the same as the LF bytes git stores (and macOS checks out).
    """
    digest = hashlib.sha256()
    for rel in sorted(files):
        path = root / rel
        digest.update(rel.encode("utf-8") + b"\0")
        digest.update(path.read_bytes().replace(b"\r\n", b"\n") if path.is_file() else b"")
        digest.update(b"\0")
    return digest.hexdigest()
