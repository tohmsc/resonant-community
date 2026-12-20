#!/usr/bin/env python3
"""Enforce repository UI, vendor, entitlement, iOS, and telemetry invariants.

Replaces unstructured prose rules with deterministic automated checks runnable
locally and in CI.
"""

from __future__ import annotations

import argparse
import ast
import io
import json
import os
import plistlib
import re
import sys
import tokenize
from pathlib import Path
from typing import Iterable

sys.path.insert(0, str(Path(__file__).resolve().parent))
import complexity_ratchet  # noqa: E402
import mirror_models  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent

BANNED_SPARKLE_STAR_GLYPHS = "✨★✦⭐🌟✩✪✫✬✭✮✯✰✴✵✶✷✸✹✧"
BANNED_SF_SYMBOL_RE = re.compile(
    r'\b(?:systemName|systemImage|iconName|imageName)\s*:\s*"([^"]+)"'
)
BANNED_WEBUI_ICON_USE_RE = re.compile(r"\bIcons\.(sparkle\w*|star\w*)\b")
BANNED_ICONS_EXPORT_RE = re.compile(r"^\s*(sparkle\w*|star\w*)\s*:", re.MULTILINE)
BANNED_ELECTRON_PROJECT_RE = re.compile(r"\belectron[-_]resonant\b", re.IGNORECASE)
ELECTRON_EXCLUSION_CONTEXT_RE = re.compile(
    r"(?:!=|\bnot\s+in\b|(?:^|[^a-z0-9])(?:forbidden|banned|disallowed|deprecated|rejected|excluded|blocked|deny|denylist|blacklist|invalid|error|errors|issue|issues|reject|violation|violations))",
    re.IGNORECASE,
)

# Matches JS/Swift strings (single, double, template/backtick) OR comments so we can
# strip comments without corrupting URLs like "https://..." inside string literals.
C_LIKE_LEX_RE = re.compile(
    r"""
    (?P<dq>"(?:\\.|[^"\\])*")
    | (?P<sq>'(?:\\.|[^'\\])*')
    | (?P<bt>`(?:\\.|[^`\\])*`)
    | (?P<line>//[^\n]*)
    | (?P<block>/\*[\s\S]*?\*/)
    """,
    re.VERBOSE | re.DOTALL,
)

SWIFT_TEXT_SCAN_DIRS = ("Sources/Resonant", "iOS/ResonantMobile")
NATIVE_TEXT_EXTS = {".swift", ".ts", ".tsx", ".js", ".jsx", ".css", ".html", ".rs"}
TOOLTIP_NONZERO_PROP_RE = re.compile(
    r"\b(delay|openDelay|delayDuration)\s*=\s*(?:\{\s*([0-9]+(?:\.[0-9]+)?)\s*\}|\"([0-9]+(?:\.[0-9]+)?)\")"
)
TOOLTIP_ZERO_DELAY_RE = re.compile(r"\bdelay\s*=\s*\{\s*0\s*\}")
NONZERO_CSS_DELAY_RE = re.compile(
    r"\b(?:transition-delay|animation-delay)\s*:\s*([^;}{]+);",
    re.IGNORECASE,
)


def strip_c_like_comments(text: str) -> str:
    """Replace // and /* */ comments with spaces while keeping string literals."""

    def _repl(match: re.Match[str]) -> str:
        if match.group("line") is not None or match.group("block") is not None:
            return re.sub(r"[^\n]", " ", match.group(0))
        return match.group(0)

    return C_LIKE_LEX_RE.sub(_repl, text)


def strip_python_comments_and_docstrings(text: str) -> str:
    """Remove Python # comments and AST docstrings so prose notes never false-positive."""
    docstring_positions: set[tuple[int, int]] = set()
    try:
        tree = ast.parse(text)
        for node in ast.walk(tree):
            if isinstance(
                node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)
            ):
                if (
                    node.body
                    and isinstance(node.body[0], ast.Expr)
                    and isinstance(node.body[0].value, ast.Constant)
                    and isinstance(node.body[0].value.value, str)
                ):
                    expr = node.body[0].value
                    docstring_positions.add((expr.lineno, expr.col_offset))
    except SyntaxError:
        pass

    kept_tokens: list[tokenize.TokenInfo] = []
    try:
        for tok in tokenize.generate_tokens(io.StringIO(text).readline):
            if tok.type == tokenize.COMMENT:
                continue
            if tok.type == tokenize.STRING and tok.start in docstring_positions:
                continue
            kept_tokens.append(tok)
        return tokenize.untokenize(kept_tokens)
    except (tokenize.TokenError, IndentationError):
        return "\n".join(
            line for line in text.splitlines() if not line.lstrip().startswith("#")
        )


def is_banned_sf_symbol(name: str) -> bool:
    lowered = name.lower()
    return (
        lowered == "sparkle"
        or lowered.startswith("sparkle.")
        or lowered == "sparkles"
        or lowered.startswith("sparkles.")
        or lowered == "star"
        or lowered.startswith("star.")
        or lowered.startswith("wand.and.stars")
    )


def _iter_files(
    root: Path, rel_dir: str, exts: set[str], exclude_test_dirs: bool = False
) -> Iterable[Path]:
    base = root / rel_dir
    if not base.exists():
        return
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(
            d
            for d in dirnames
            if d not in {".git", ".build", "node_modules", "target", "__pycache__"}
            and not (exclude_test_dirs and d in {"__tests__", "Tests", "tests"})
        )
        for fname in sorted(filenames):
            path = Path(dirpath) / fname
            if path.suffix in exts:
                yield path


def _extract_jsx_opening_tags(text: str, tag_name: str) -> list[tuple[int, str]]:
    """Extract `<TagName ...>` opening tags respecting braces and string literals."""
    tags: list[tuple[int, str]] = []
    needle = f"<{tag_name}"
    idx = 0
    n = len(text)
    while True:
        start = text.find(needle, idx)
        if start < 0:
            break
        after = start + len(needle)
        if after < n and (text[after].isalnum() or text[after] in "_."):
            idx = after
            continue
        brace_depth = 0
        quote: str | None = None
        i = after
        while i < n:
            ch = text[i]
            if quote is not None:
                if ch == "\\" and i + 1 < n:
                    i += 2
                    continue
                if ch == quote:
                    quote = None
            else:
                if ch in ('"', "'", "`"):
                    quote = ch
                elif ch == "{":
                    brace_depth += 1
                elif ch == "}" and brace_depth > 0:
                    brace_depth -= 1
                elif ch == ">" and brace_depth == 0:
                    line = text.count("\n", 0, start) + 1
                    tags.append((line, text[start : i + 1]))
                    idx = i + 1
                    break
            i += 1
        else:
            break
    return tags


def _extract_swift_function_body(text: str, signature_prefix: str) -> str | None:
    pos = text.find(signature_prefix)
    if pos < 0:
        return None
    i = pos + len(signature_prefix)
    n = len(text)
    paren_depth = 1 if signature_prefix.endswith("(") else 0
    while i < n:
        ch = text[i]
        if ch == "(":
            paren_depth += 1
        elif ch == ")":
            paren_depth = max(0, paren_depth - 1)
        elif ch == "{" and paren_depth == 0:
            break
        i += 1
    if i >= n or text[i] != "{":
        return None
    brace_depth = 0
    start = i
    quote: str | None = None
    while i < n:
        ch = text[i]
        if quote is not None:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == quote:
                quote = None
        else:
            if ch == '"':
                quote = ch
            elif ch == "{":
                brace_depth += 1
            elif ch == "}":
                brace_depth -= 1
                if brace_depth == 0:
                    return text[start : i + 1]
        i += 1
    return None


def _is_zero_delay_value(raw: str) -> bool:
    parts = [p.strip().lower() for p in raw.split(",") if p.strip()]
    if not parts:
        return True
    return all(re.fullmatch(r"0+(?:\.0+)?(?:ms|s)?", p) is not None for p in parts)


def check_no_sparkle_or_star_icons(root: Path) -> list[str]:
    violations: list[str] = []

    glyph_scan_roots = [
        ("WebUI/src", {".ts", ".tsx", ".js", ".jsx", ".css"}, True),
        ("Sources/Resonant", {".swift"}, True),
        ("iOS/ResonantMobile", {".swift"}, True),
        ("Windows/src", {".rs"}, True),
        ("Windows/assets", {".html", ".css", ".js"}, True),
    ]
    for rel_dir, exts, excl_tests in glyph_scan_roots:
        for path in _iter_files(root, rel_dir, exts, exclude_test_dirs=excl_tests):
            text = path.read_text(encoding="utf-8", errors="ignore")
            stripped = strip_c_like_comments(text)
            rel = path.relative_to(root)
            for glyph in BANNED_SPARKLE_STAR_GLYPHS:
                if glyph in stripped:
                    violations.append(
                        f"{rel}: banned sparkle/star glyph {glyph!r} found"
                    )

            if path.suffix == ".swift":
                for match in BANNED_SF_SYMBOL_RE.finditer(stripped):
                    sym = match.group(1)
                    if is_banned_sf_symbol(sym):
                        line = text.count("\n", 0, match.start()) + 1
                        violations.append(
                            f"{rel}:{line}: banned sparkle/star SF Symbol {sym!r}"
                        )

            if path.suffix in {".ts", ".tsx", ".js", ".jsx"}:
                for match in BANNED_WEBUI_ICON_USE_RE.finditer(stripped):
                    line = text.count("\n", 0, match.start()) + 1
                    violations.append(
                        f"{rel}:{line}: banned WebUI icon reference Icons.{match.group(1)}"
                    )

    icons_tsx = root / "WebUI/src/components/Icons.tsx"
    if icons_tsx.exists():
        text = strip_c_like_comments(icons_tsx.read_text(encoding="utf-8"))
        m_icons = re.search(r"export const Icons\s*=\s*\{([\s\S]*?)\};", text)
        if m_icons:
            body = m_icons.group(1)
            for key_match in BANNED_ICONS_EXPORT_RE.finditer(body):
                violations.append(
                    f"WebUI/src/components/Icons.tsx: banned icon key {key_match.group(1)!r}"
                )

    bundle = root / "Sources/Resonant/WebUIBundle/index.html"
    if bundle.exists():
        bundle_text = bundle.read_text(encoding="utf-8", errors="ignore")
        for glyph in BANNED_SPARKLE_STAR_GLYPHS:
            if glyph in bundle_text:
                violations.append(
                    f"Sources/Resonant/WebUIBundle/index.html: banned sparkle/star glyph {glyph!r}"
                )

    win_indicator = root / "Windows/assets/indicator.html"
    if win_indicator.exists():
        win_text = strip_c_like_comments(win_indicator.read_text(encoding="utf-8"))
        if re.search(r"\b(?:sparkle|star-icon)\b", win_text, re.IGNORECASE):
            violations.append(
                "Windows/assets/indicator.html: banned sparkle/star icon identifier"
            )

    return violations


def check_instant_tooltips(root: Path) -> list[str]:
    violations: list[str] = []

    for path in _iter_files(
        root, "WebUI/src", {".ts", ".tsx", ".js", ".jsx"}, exclude_test_dirs=True
    ):
        raw = path.read_text(encoding="utf-8", errors="ignore")
        text = strip_c_like_comments(raw)
        rel = path.relative_to(root)

        for line, tag in _extract_jsx_opening_tags(text, "Tooltip.Trigger"):
            if not TOOLTIP_ZERO_DELAY_RE.search(tag):
                violations.append(
                    f"{rel}:{line}: <Tooltip.Trigger> must specify delay={{0}}"
                )
            for prop_match in TOOLTIP_NONZERO_PROP_RE.finditer(tag):
                val = float(prop_match.group(2) or prop_match.group(3))
                if val > 0:
                    violations.append(
                        f"{rel}:{line}: <Tooltip.Trigger> has non-zero {prop_match.group(1)}={val}"
                    )

        for parent_tag in ("Tooltip.Provider", "Tooltip.Root"):
            for line, tag in _extract_jsx_opening_tags(text, parent_tag):
                for prop_match in TOOLTIP_NONZERO_PROP_RE.finditer(tag):
                    val = float(prop_match.group(2) or prop_match.group(3))
                    if val > 0:
                        violations.append(
                            f"{rel}:{line}: <{parent_tag}> has non-zero {prop_match.group(1)}={val}"
                        )

    tips_ts = root / "WebUI/src/tips.ts"
    if tips_ts.exists():
        tips_text = strip_c_like_comments(tips_ts.read_text(encoding="utf-8"))
        if re.search(r"\bset(?:Timeout|Interval)\s*\(", tips_text):
            violations.append(
                "WebUI/src/tips.ts: shared tooltip engine must never use setTimeout/setInterval"
            )

    for path in _iter_files(root, "WebUI/src", {".css"}, exclude_test_dirs=True):
        css = strip_c_like_comments(path.read_text(encoding="utf-8", errors="ignore"))
        rel = path.relative_to(root)
        for block_match in re.finditer(r"([^{}@]+)\{([^{}]*)\}", css):
            selector = block_match.group(1)
            body = block_match.group(2)
            if ".tip" not in selector:
                continue
            for delay_match in NONZERO_CSS_DELAY_RE.finditer(body):
                val = delay_match.group(1).strip()
                if not _is_zero_delay_value(val):
                    violations.append(
                        f"{rel}: tooltip CSS rule ({selector.strip()}) sets non-zero delay ({val})"
                    )

    visuals = root / "Sources/Resonant/Notch/OriginalNotchVisuals.swift"
    if visuals.exists():
        vis_text = strip_c_like_comments(visuals.read_text(encoding="utf-8"))
        marker = "final class FloatingTooltipPresenter"
        idx = vis_text.find(marker)
        if idx < 0:
            violations.append(
                "Sources/Resonant/Notch/OriginalNotchVisuals.swift: missing FloatingTooltipPresenter"
            )
        else:
            show_body = _extract_swift_function_body(vis_text[idx:], "func show(")
            if show_body is None:
                violations.append(
                    "Sources/Resonant/Notch/OriginalNotchVisuals.swift: missing FloatingTooltipPresenter.show"
                )
            else:
                for forbidden in ("Task.sleep", "asyncAfter", ".delay("):
                    if forbidden in show_body:
                        violations.append(
                            f"Sources/Resonant/Notch/OriginalNotchVisuals.swift: FloatingTooltipPresenter.show uses forbidden delay {forbidden!r}"
                        )

    win_indicator = root / "Windows/assets/indicator.html"
    if win_indicator.exists():
        win_raw = win_indicator.read_text(encoding="utf-8", errors="ignore")
        win_css = re.search(r"#tip\s*\{([^}]*)\}", win_raw)
        if win_css:
            for delay_match in NONZERO_CSS_DELAY_RE.finditer(win_css.group(1)):
                val = delay_match.group(1).strip()
                if not _is_zero_delay_value(val):
                    violations.append(
                        f"Windows/assets/indicator.html: #tip CSS sets non-zero delay ({val})"
                    )
        show_tip = re.search(
            r"function\s+showTipFor\s*\([^)]*\)\s*\{([\s\S]*?)\n\s*\}", win_raw
        )
        if show_tip and "setTimeout" in strip_c_like_comments(show_tip.group(1)):
            violations.append(
                "Windows/assets/indicator.html: showTipFor must not delay with setTimeout"
            )

    return violations


def check_keyboard_shortcuts_no_bundle_module(root: Path) -> list[str]:
    violations: list[str] = []
    for path in _iter_files(
        root, "Vendor/KeyboardShortcuts/Sources", {".swift"}, exclude_test_dirs=False
    ):
        stripped = strip_c_like_comments(path.read_text(encoding="utf-8"))
        for match in re.finditer(r"\.module\b", stripped):
            line = stripped.count("\n", 0, match.start()) + 1
            violations.append(
                f"{path.relative_to(root)}:{line}: vendored KeyboardShortcuts must not reference .module"
            )
    return violations


def check_release_entitlements(root: Path) -> list[str]:
    violations: list[str] = []
    ent_path = root / "Sources/Resonant/Resources/Resonant.entitlements"
    if not ent_path.exists():
        return ["Sources/Resonant/Resources/Resonant.entitlements: file missing"]
    data = plistlib.loads(ent_path.read_bytes())
    if data.get("com.apple.security.get-task-allow") is True:
        violations.append(
            "Sources/Resonant/Resources/Resonant.entitlements: com.apple.security.get-task-allow must not be true in release entitlements"
        )
    required_true = (
        "com.apple.security.device.audio-input",
        "com.apple.security.personal-information.calendars",
        "com.apple.security.network.client",
    )
    for key in required_true:
        if data.get(key) is not True:
            violations.append(
                f"Sources/Resonant/Resources/Resonant.entitlements: missing required true entitlement {key}"
            )
    return violations


def check_ios_app_group_and_keyboard(root: Path) -> list[str]:
    violations: list[str] = []
    app_ent = root / "iOS/ResonantMobile/ResonantMobile/ResonantMobile.entitlements"
    kbd_ent = root / "iOS/ResonantMobile/ResonantKeyboard/ResonantKeyboard.entitlements"
    ipc_swift = root / "iOS/ResonantMobile/Shared/SharedDictationIPC.swift"

    if not (app_ent.exists() and kbd_ent.exists() and ipc_swift.exists()):
        return violations

    app_groups = plistlib.loads(app_ent.read_bytes()).get(
        "com.apple.security.application-groups", []
    )
    kbd_groups = plistlib.loads(kbd_ent.read_bytes()).get(
        "com.apple.security.application-groups", []
    )
    ipc_text = strip_c_like_comments(ipc_swift.read_text(encoding="utf-8"))
    m = re.search(r'static\s+let\s+appGroupID\s*=\s*"([^"]+)"', ipc_text)
    if not m:
        violations.append(
            "iOS/ResonantMobile/Shared/SharedDictationIPC.swift: missing SharedDictationConstants.appGroupID"
        )
    else:
        group_id = m.group(1)
        if app_groups != kbd_groups or group_id not in app_groups:
            violations.append(
                f"iOS App Group mismatch: SharedDictationConstants={group_id!r}, app={app_groups!r}, keyboard={kbd_groups!r}"
            )

    for path in _iter_files(
        root, "iOS/ResonantMobile/ResonantKeyboard", {".swift"}, exclude_test_dirs=False
    ):
        stripped = strip_c_like_comments(path.read_text(encoding="utf-8"))
        for match in re.finditer(r"\bopenURL\b", stripped):
            line = stripped.count("\n", 0, match.start()) + 1
            violations.append(
                f"{path.relative_to(root)}:{line}: ResonantKeyboard must not call openURL (App Review §4.4.1)"
            )

    return violations


def _python_electron_references(raw: str) -> list[int]:
    """Return 1-based line numbers of non-exclusion electron-resonant string/code refs."""
    try:
        tree = ast.parse(raw)
    except SyntaxError:
        stripped = "\n".join(
            line for line in raw.splitlines() if not line.lstrip().startswith("#")
        )
        return [1] if BANNED_ELECTRON_PROJECT_RE.search(stripped) else []

    docstrings: set[int] = set()
    parent_map: dict[int, ast.AST] = {}
    for node in ast.walk(tree):
        for child in ast.iter_child_nodes(node):
            parent_map[id(child)] = node
        if isinstance(
            node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)
        ):
            if (
                node.body
                and isinstance(node.body[0], ast.Expr)
                and isinstance(node.body[0].value, ast.Constant)
                and isinstance(node.body[0].value.value, str)
            ):
                docstrings.add(id(node.body[0].value))

    bad_lines: list[int] = []
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Constant) and isinstance(node.value, str)):
            continue
        if id(node) in docstrings:
            continue
        if not BANNED_ELECTRON_PROJECT_RE.search(node.value):
            continue

        # Walk up to the enclosing statement / assignment to see if this is an explicit guard/denylist.
        cur: ast.AST | None = node
        stmt: ast.AST = node
        is_guard = False
        while cur is not None:
            if isinstance(cur, (ast.Compare, ast.Raise, ast.Assert)):
                src = ast.get_source_segment(raw, cur) or ""
                if (
                    isinstance(cur, ast.Raise)
                    or isinstance(cur, ast.Assert)
                    or ELECTRON_EXCLUSION_CONTEXT_RE.search(src)
                ):
                    is_guard = True
                    break
            if isinstance(cur, ast.stmt):
                stmt = cur
                break
            cur = parent_map.get(id(cur))

        if not is_guard:
            stmt_src = ast.get_source_segment(raw, stmt) or ""
            if ELECTRON_EXCLUSION_CONTEXT_RE.search(stmt_src):
                is_guard = True

        if not is_guard:
            bad_lines.append(node.lineno)

    return bad_lines


def check_no_electron_telemetry(root: Path) -> list[str]:
    violations: list[str] = []
    self_rel = Path("scripts/check_repo_invariants.py")

    for rel_dir, exts in (
        ("Sources/Resonant", {".swift"}),
        ("WebUI/src", {".ts", ".tsx", ".js", ".jsx"}),
        ("Windows/src", {".rs"}),
    ):
        for path in _iter_files(root, rel_dir, exts, exclude_test_dirs=True):
            stripped = strip_c_like_comments(
                path.read_text(encoding="utf-8", errors="ignore")
            )
            if BANNED_ELECTRON_PROJECT_RE.search(stripped):
                violations.append(
                    f"{path.relative_to(root)}: active code references deprecated electron-resonant"
                )

    for path in _iter_files(root, "scripts", {".py", ".sh"}, exclude_test_dirs=True):
        rel = path.relative_to(root)
        if rel == self_rel:
            continue
        raw = path.read_text(encoding="utf-8", errors="ignore")
        if path.suffix == ".py":
            for lineno in _python_electron_references(raw):
                violations.append(
                    f"{rel}:{lineno}: script references deprecated electron-resonant"
                )
        else:
            stripped = "\n".join(
                line for line in raw.splitlines() if not line.lstrip().startswith("#")
            )
            if BANNED_ELECTRON_PROJECT_RE.search(stripped):
                violations.append(
                    f"{rel}: script references deprecated electron-resonant"
                )

    analytics_mgr = root / "Sources/Resonant/Analytics/AnalyticsManager.swift"
    if analytics_mgr.exists():
        if '"resonant_swift"' not in analytics_mgr.read_text(encoding="utf-8"):
            violations.append(
                'Sources/Resonant/Analytics/AnalyticsManager.swift: missing analytics_source "resonant_swift"'
            )

    return violations


BANNED_DICTATION_QUALITY_PII_KEYS = (
    "install_id",
    "dictation_id",
    "transcript",
    "raw_transcript",
    "pasted_text",
    "edited_text",
    "window_title",
    "url",
    "bundle_id",
    "app_name",
    "model_path",
)


def _extract_swift_key_literals(text: str, symbol: str) -> set[str]:
    """Extract string literals inside `static let <symbol> ... = ... [ ... ]`."""
    idx = text.find(symbol)
    if idx < 0:
        return set()
    bracket_start = text.find("[", idx)
    if bracket_start < 0:
        return set()
    bracket_end = text.find("]", bracket_start)
    if bracket_end < 0:
        return set()
    return set(re.findall(r'"([^"]+)"', text[bracket_start : bracket_end + 1]))


def check_dictation_quality_contract(root: Path) -> list[str]:
    """Enforce closed aggregate schema v4, 128-key cap, and PII/scoping invariants."""
    violations: list[str] = []

    dq_pipe = root / "Sources/Resonant/Analytics/DictationQualityPipeline.swift"
    if dq_pipe.exists():
        pipe_text = strip_c_like_comments(dq_pipe.read_text(encoding="utf-8"))
        if not re.search(r'"schema_version"\s*:\s*4\b', pipe_text):
            violations.append(
                'Sources/Resonant/Analytics/DictationQualityPipeline.swift: missing "schema_version": 4'
            )
        for req in ('"quality_evaluable"', '"readback_status"'):
            if req not in pipe_text:
                violations.append(
                    f"Sources/Resonant/Analytics/DictationQualityPipeline.swift: missing {req}"
                )

    analytics_mgr = root / "Sources/Resonant/Analytics/AnalyticsManager.swift"
    if analytics_mgr.exists():
        mgr_text = strip_c_like_comments(analytics_mgr.read_text(encoding="utf-8"))
        if not re.search(r"\bmaxDictationQualityProperties\s*=\s*128\b", mgr_text):
            violations.append(
                "Sources/Resonant/Analytics/AnalyticsManager.swift: maxDictationQualityProperties must equal 128"
            )
        allowed_keys = _extract_swift_key_literals(
            mgr_text, "aggregateEventBasePropertyKeys"
        ) | _extract_swift_key_literals(mgr_text, "dictationQualityPropertyKeys")
        if allowed_keys:
            leaked = sorted(k for k in BANNED_DICTATION_QUALITY_PII_KEYS if k in allowed_keys)
            if leaked:
                violations.append(
                    f"Sources/Resonant/Analytics/AnalyticsManager.swift: forbidden PII/ID keys in dictation_quality_v1 allowlist: {', '.join(leaked)}"
                )

    cleanup_pipe = root / "Sources/Resonant/Cloud/DictationCleanupPipeline.swift"
    if cleanup_pipe.is_file():
        cleanup_code = strip_c_like_comments(
            cleanup_pipe.read_text(encoding="utf-8", errors="ignore")
        )
        if re.search(r"\bpath\s*:\s*resolved\.engineLabel\b", cleanup_code):
            violations.append(
                "Sources/Resonant/Cloud/DictationCleanupPipeline.swift: direct-AI cleanup_path must map resolved.engineLabel through closedDirectAICleanupPath(for:) rather than emitting raw labels"
            )

    self_rel = Path("scripts/check_repo_invariants.py")
    for path in _iter_files(root, "scripts", {".py"}, exclude_test_dirs=True):
        rel = path.relative_to(root)
        if rel == self_rel:
            continue
        code = strip_python_comments_and_docstrings(
            path.read_text(encoding="utf-8", errors="ignore")
        )
        if '"dictation_quality_v1"' not in code and "'dictation_quality_v1'" not in code:
            continue
        for required_tok in ("resonant_swift", "quality_evaluable", "schema_version"):
            if required_tok not in code:
                violations.append(
                    f"{rel}: dictation_quality_v1 query/validator must scope to {required_tok!r}"
                )

    return violations


DELETED_PR_188_DOCS = (
    "DEV_LOG.md",
    "WebUI/README.md",
    "Windows/docs/PARITY.md",
    "Vendor/KeyboardShortcuts.md",
    "Vendor/NemoTextProcessing.md",
    "docs/cloud-processing-implementation-checklist.md",
    "docs/cloud-processing-improvement-spec.md",
    "docs/dictation-pipeline.md",
    "docs/dictation-quality-pipeline.md",
    "docs/environment-staging.md",
    "docs/founder-growth-operating-system.md",
    "docs/free-offline-backup-state-machine.md",
    "docs/hotkey-gesture-state-machine.md",
    "docs/ios-offline-sync.md",
    "docs/jev-exemplar-review.md",
    "docs/meeting-recap-sharing-rollout.md",
    "docs/microphone-routing.md",
    "docs/release-distribution-checklist.md",
    "docs/swift-product-data-operating-plan.md",
    "docs/unified-analytics-dashboard.md",
)
DELETED_DOC_REF_RE = re.compile("|".join(re.escape(p) for p in DELETED_PR_188_DOCS))
RAW_PII_FIELD_RE = re.compile(
    r"\b(?:transcript|pasted_text|edited_text|selected_text|clipboard|window_title)\b"
)
SOURCE_DOC_REF_EXTS = {
    ".swift",
    ".ts",
    ".tsx",
    ".css",
    ".html",
    ".rs",
    ".py",
    ".sh",
    ".plist",
    ".entitlements",
    ".toml",
    ".yml",
    ".yaml",
    ".h",
    ".c",
    ".m",
    ".mm",
}


def check_qwen3_vendor_invariants(root: Path) -> list[str]:
    violations: list[str] = []
    for path in _iter_files(
        root, "Sources/Resonant/Models/Qwen3", {".swift"}, exclude_test_dirs=True
    ):
        raw = path.read_text(encoding="utf-8")
        rel = path.relative_to(root)
        if "Apache License 2.0" not in raw:
            violations.append(f"{rel}: missing Apache License 2.0 attribution")
        stripped = strip_c_like_comments(raw)
        if re.search(
            r"\bpublic\s+(?:struct|class|enum|protocol|actor|func|var|let|typealias|init)\b",
            stripped,
        ):
            violations.append(
                f"{rel}: vendored Qwen3 types must remain internal, not public"
            )
        if re.search(r"\bDownloadUtils\b", stripped):
            violations.append(
                f"{rel}: must not depend on removed FluidAudio DownloadUtils"
            )
        if re.search(r"\bRepo(?:\s*\(|\.)", stripped):
            violations.append(
                f"{rel}: must not use upstream FluidAudio Repo downloader"
            )
    return violations


def _extract_brace_body(text: str, header_re: str) -> str | None:
    match = re.search(header_re, text)
    if not match:
        return None
    open_idx = text.find("{", match.start())
    if open_idx < 0:
        return None
    depth = 0
    for idx in range(open_idx, len(text)):
        if text[idx] == "{":
            depth += 1
        elif text[idx] == "}":
            depth -= 1
            if depth == 0:
                return text[open_idx + 1 : idx]
    return None


def _extract_array_strings(text: str, start_marker: str, end_marker: str) -> list[str] | None:
    if start_marker not in text:
        return None
    tail = text.split(start_marker, 1)[1]
    if end_marker not in tail:
        return None
    return re.findall(r'"([^"]+)"', tail.split(end_marker, 1)[0])


def check_cross_platform_bridge_contract(root: Path) -> list[str]:
    ts_path = root / "WebUI/src/bridge.ts"
    swift_path = root / "Sources/Resonant/UI/WebMain/WebUIBridge.swift"
    rs_path = root / "Windows/src/ui/bridge.rs"
    present = [p for p in (ts_path, swift_path, rs_path) if p.exists()]
    if not present:
        return []
    if len(present) < 3:
        return [
            f"{p.relative_to(root)}: missing for cross-platform bridge contract check"
            for p in (ts_path, swift_path, rs_path)
            if not p.exists()
        ]

    violations: list[str] = []
    ts_src = strip_c_like_comments(ts_path.read_text(encoding="utf-8"))
    ts_methods = _extract_array_strings(ts_src, "export const BRIDGE_METHODS = [", "] as const")
    ts_events = _extract_array_strings(ts_src, "export const PUSH_EVENTS = [", "] as const")
    if ts_methods is None or ts_events is None:
        return [
            "WebUI/src/bridge.ts: missing BRIDGE_METHODS or PUSH_EVENTS array literals"
        ]

    swift_src = strip_c_like_comments(swift_path.read_text(encoding="utf-8"))
    rpc_body = _extract_brace_body(swift_src, r"\benum RPCMethod\b")
    if rpc_body is None:
        return [
            "Sources/Resonant/UI/WebMain/WebUIBridge.swift: missing enum RPCMethod"
        ]
    swift_methods = re.findall(r'\bcase\s+\w+\s*=\s*"([^"]+)"', rpc_body)
    swift_events: set[str] = set()
    for p in _iter_files(
        root, "Sources/Resonant/UI/WebMain", {".swift"}, exclude_test_dirs=True
    ):
        p_code = strip_c_like_comments(p.read_text(encoding="utf-8"))
        for m in re.finditer(r'\b(?:push|deliver)\(\s*"([^"]+)"', p_code):
            swift_events.add(m.group(1))

    rs_src = strip_c_like_comments(rs_path.read_text(encoding="utf-8"))
    rs_methods = None
    if "pub const SUPPORTED_BRIDGE_METHODS" in rs_src:
        rs_methods = _extract_array_strings(
            rs_src.split("pub const SUPPORTED_BRIDGE_METHODS", 1)[1], "= [", "];"
        )
    rs_events = None
    if "pub const SUPPORTED_PUSH_EVENTS" in rs_src:
        rs_events = _extract_array_strings(
            rs_src.split("pub const SUPPORTED_PUSH_EVENTS", 1)[1], "= [", "];"
        )
    if rs_methods is None or rs_events is None:
        return [
            "Windows/src/ui/bridge.rs: missing SUPPORTED_BRIDGE_METHODS or SUPPORTED_PUSH_EVENTS"
        ]

    if len(set(ts_methods)) != len(ts_methods):
        violations.append("WebUI/src/bridge.ts: duplicate entries in BRIDGE_METHODS")
    if len(set(ts_events)) != len(ts_events):
        violations.append("WebUI/src/bridge.ts: duplicate entries in PUSH_EVENTS")
    if len(set(rs_methods)) != len(rs_methods):
        violations.append("Windows/src/ui/bridge.rs: duplicate entries in SUPPORTED_BRIDGE_METHODS")
    if len(set(rs_events)) != len(rs_events):
        violations.append("Windows/src/ui/bridge.rs: duplicate entries in SUPPORTED_PUSH_EVENTS")
    if set(ts_methods) != set(swift_methods):
        violations.append(
            f"TS vs Swift RPC methods drifted: {sorted(set(ts_methods) ^ set(swift_methods))}"
        )
    if set(ts_methods) != set(rs_methods):
        violations.append(
            f"TS vs Rust RPC methods drifted: {sorted(set(ts_methods) ^ set(rs_methods))}"
        )
    if set(ts_events) != swift_events:
        violations.append(
            f"TS vs Swift push events drifted: {sorted(set(ts_events) ^ swift_events)}"
        )
    if set(ts_events) != set(rs_events):
        violations.append(
            f"TS vs Rust push events drifted: {sorted(set(ts_events) ^ set(rs_events))}"
        )
    return violations


def check_no_developer_home_paths(root: Path) -> list[str]:
    violations: list[str] = []
    needle = "/Users/" + "tms/"
    skip_rel = {
        Path("scripts/check_repo_invariants.py"),
        Path("scripts/export_community_edition.sh"),
    }
    for rel_dir in ("Sources", "WebUI/src", "Windows/src", "iOS", "scripts"):
        for path in _iter_files(root, rel_dir, SOURCE_DOC_REF_EXTS, exclude_test_dirs=True):
            rel = path.relative_to(root)
            if rel in skip_rel:
                continue
            txt = path.read_text(encoding="utf-8", errors="ignore")
            if needle in txt:
                violations.append(f"{rel}: contains hardcoded {needle!r} path")
    return violations


def check_no_broken_doc_references(root: Path) -> list[str]:
    violations: list[str] = []
    skip_rel = {
        Path("scripts/check_repo_invariants.py"),
        Path("scripts/export_community_edition.sh"),
    }
    candidates: list[Path] = []
    for rel_dir in ("Sources", "WebUI/src", "Windows/src", "iOS", "scripts"):
        candidates.extend(
            _iter_files(root, rel_dir, SOURCE_DOC_REF_EXTS, exclude_test_dirs=True)
        )
    for extra in (
        "Package.swift",
        "CLAUDE.md",
        "UBIQUITOUS_LANGUAGE.md",
        "docs/analytics-contract.md",
    ):
        extra_path = root / extra
        if extra_path.is_file():
            candidates.append(extra_path)

    for path in candidates:
        rel = path.relative_to(root)
        if rel in skip_rel or rel.parts[:2] == ("scripts", "tests"):
            continue
        txt = path.read_text(encoding="utf-8", errors="ignore")
        match = DELETED_DOC_REF_RE.search(txt)
        if match:
            violations.append(f"{rel}: references pruned doc {match.group(0)!r}")
    return violations


def check_posthog_queries_no_raw_text_fields(root: Path) -> list[str]:
    posthog = root / "scripts/setup_posthog_analytics.py"
    if not posthog.exists():
        return []
    src = posthog.read_text(encoding="utf-8")
    tree = ast.parse(src, filename=str(posthog))
    docstring_ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(
            node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)
        ):
            if (
                node.body
                and isinstance(node.body[0], ast.Expr)
                and isinstance(node.body[0].value, ast.Constant)
                and isinstance(node.body[0].value.value, str)
            ):
                docstring_ids.add(id(node.body[0].value))

    violations: list[str] = []
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Constant)
            and isinstance(node.value, str)
            and id(node) not in docstring_ids
        ):
            match = RAW_PII_FIELD_RE.search(node.value)
            if match:
                violations.append(
                    f"scripts/setup_posthog_analytics.py:{node.lineno}: references raw text field {match.group(0)!r}"
                )
    return violations


def check_indicator_clips(root: Path) -> list[str]:
    """The filmed indicator clips (Settings › Indicators): manifest and files agree,
    every file fits its budget, none is inlined into index.html, and the manifest
    was made from the Swift sources as they are now."""
    clipsource = _indicator_clipsource()
    violations: list[str] = []
    manifest_path = root / clipsource.MANIFEST
    indicators = root / clipsource.INDICATORS_DIR
    index_html = root / clipsource.BUNDLE_INDEX

    if index_html.is_file() and "data:image/gif" in index_html.read_text(encoding="utf-8", errors="replace"):
        violations.append(
            f"{clipsource.BUNDLE_INDEX}: inlines a GIF (data:image/gif); indicator clips load from ./indicators/"
        )
    if not manifest_path.is_file():
        if indicators.is_dir() and any(indicators.iterdir()):
            violations.append(f"{clipsource.INDICATORS_DIR}: has files but {clipsource.MANIFEST} is missing")
        return violations

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return violations + [f"{clipsource.MANIFEST}: not valid JSON ({exc})"]

    if manifest.get("frameDelayCs") != clipsource.FRAME_DELAY_CS:
        violations.append(f"{clipsource.MANIFEST}: frameDelayCs must be {clipsource.FRAME_DELAY_CS}")

    named: dict[str, tuple[int, int]] = {}  # file -> (recorded bytes, budget)
    for clip in manifest.get("clips", []):
        cid = clip.get("id", "?")
        themes = clip.get("themes", {})
        if set(themes) != set(clipsource.THEMES):
            violations.append(f"{clipsource.MANIFEST}: clip '{cid}' needs exactly {list(clipsource.THEMES)} files")
        for theme, entry in themes.items():
            named[entry.get("poster", "")] = (entry.get("posterBytes", -1), clipsource.POSTER_MAX_BYTES)
            if "gif" in entry:
                named[entry["gif"]] = (entry.get("gifBytes", -1), clipsource.GIF_MAX_BYTES)
            elif not clip.get("posterOnly"):
                violations.append(f"{clipsource.MANIFEST}: clip '{cid}' ({theme}) has no GIF but is not posterOnly")
        if clip.get("sourceHash") != manifest.get("sourceHash"):
            violations.append(f"{clipsource.MANIFEST}: clip '{cid}' sourceHash differs from the manifest's")

    on_disk = {p.name: p for p in indicators.iterdir() if p.is_file() and not p.name.startswith(".")} if indicators.is_dir() else {}
    for name in sorted(set(named) - set(on_disk)):
        violations.append(f"{clipsource.INDICATORS_DIR}/{name}: listed in {clipsource.MANIFEST} but missing")
    for name in sorted(set(on_disk) - set(named)):
        violations.append(f"{clipsource.INDICATORS_DIR}/{name}: not in {clipsource.MANIFEST} (stale clip?)")
    total = 0
    for name in sorted(set(named) & set(on_disk)):
        size = on_disk[name].stat().st_size
        total += size
        recorded, budget = named[name]
        if size != recorded:
            violations.append(f"{clipsource.INDICATORS_DIR}/{name}: is {size} B but the manifest records {recorded} B")
        if size > budget:
            violations.append(f"{clipsource.INDICATORS_DIR}/{name}: {size / 1024:.0f} KB is over its {budget // 1024} KB budget")
    if total > clipsource.TOTAL_MAX_BYTES:
        violations.append(
            f"{clipsource.INDICATORS_DIR}: {total / 1024 / 1024:.2f} MB is over the "
            f"{clipsource.TOTAL_MAX_BYTES // (1024 * 1024)} MB budget"
        )

    current = clipsource.source_hash(root)
    if manifest.get("sourceHash") != current or tuple(manifest.get("sourceFiles", ())) != clipsource.SOURCE_FILES:
        violations.append(
            f"{clipsource.MANIFEST}: sourceHash is stale (an indicator view or its capture scene changed). "
            "Re-film with scripts/indicator_clips/capture.sh, or, when the change does not alter what the clips show, "
            "run python3 scripts/indicator_clips/encode.py --accept"
        )
    return violations


def _indicator_clipsource():
    clips_dir = Path(__file__).resolve().parent / "indicator_clips"
    if str(clips_dir) not in sys.path:
        sys.path.insert(0, str(clips_dir))
    import clipsource  # noqa: E402

    return clipsource


def check_model_manifest_and_mirror_invariants(root: Path) -> list[str]:
    """Validate pinned model manifests, mirror routing, and cross-platform Cohere 2 parity."""
    violations: list[str] = []
    models_dir = root / "Sources/Resonant/Models"
    manifests: dict[str, tuple[str, str, list[tuple[str, int, str]]]] = {}

    if models_dir.is_dir():
        for manifest_path in sorted(models_dir.glob("*Manifest.swift")):
            rel = manifest_path.relative_to(root).as_posix()
            text = manifest_path.read_text(encoding="utf-8", errors="replace")
            try:
                parsed_files = mirror_models.parse_manifest_text(text, rel)
            except ValueError as error:
                violations.append(str(error))
                continue
            repo, rev = parsed_files[0].repo, parsed_files[0].revision
            entries: list[tuple[str, int, str]] = []
            for model_file in parsed_files:
                file_path, size, digest = model_file.path, model_file.size, model_file.sha256
                if not file_path or file_path.startswith("/") or ".." in Path(file_path).parts:
                    violations.append(f"{rel}: unsafe manifest file path {file_path!r}")
                if size <= 0:
                    violations.append(f"{rel}: file {file_path!r} must have positive byte size")
                entries.append((file_path, size, digest))
            manifests[manifest_path.name] = (repo, rev, entries)

    for adapter_name in ("CohereTranscribeAdapter.swift", "CohereTranscribe2Adapter.swift"):
        adapter_path = models_dir / adapter_name
        if adapter_path.is_file():
            adapter_text = adapter_path.read_text(encoding="utf-8", errors="replace")
            if re.search(r'\bbaseURLs\s*=', adapter_text):
                violations.append(
                    f"Sources/Resonant/Models/{adapter_name}: "
                    "must use ResumableModelDownloader default [mirrorBaseURL, huggingFaceBaseURL] instead of overriding baseURLs"
                )

    shared_store_path = root / "Sources/Resonant/Features/Meetings/Transcription/MeetingSharedModelStore.swift"
    if shared_store_path.is_file():
        store_text = shared_store_path.read_text(encoding="utf-8", errors="replace")
        store_code = "\n".join(line for line in store_text.splitlines() if not line.lstrip().startswith("//"))
        if "loadFromCache(" in store_code:
            violations.append(
                "Sources/Resonant/Features/Meetings/Transcription/MeetingSharedModelStore.swift: "
                "use AsrModels.loadLocal instead of AsrModels.loadFromCache"
            )

    catalog_rs = root / "Windows/src/models/catalog.rs"
    ios_engine = root / "iOS/ResonantMobile/ResonantMobile/Services/CohereTranscribe2NanoMobileEngine.swift"
    cohere_specs = (
        ("CohereTranscribe2NanoManifest.swift", "cohere-transcribe-2-nano-q8"),
        ("CohereTranscribe2LargeManifest.swift", "cohere-transcribe-2-q8"),
    )
    if catalog_rs.is_file():
        catalog_text = catalog_rs.read_text(encoding="utf-8", errors="replace")
        catalog_no_underscores = re.sub(r"(?<=\d)_(?=\d)", "", catalog_text)
        for manifest_name, windows_id in cohere_specs:
            parsed = manifests.get(manifest_name)
            if parsed is None or f'"{windows_id}"' not in catalog_text:
                continue
            repo, rev, entries = parsed
            rel_path, size, digest = entries[0]
            expected_url = f"https://huggingface.co/{repo}/resolve/{rev}/{rel_path}"
            if expected_url not in catalog_text:
                violations.append(f"Windows/src/models/catalog.rs ({windows_id}): URL drifted from {manifest_name} ({expected_url})")
            if str(size) not in catalog_no_underscores:
                violations.append(f"Windows/src/models/catalog.rs ({windows_id}): size {size} missing vs {manifest_name}")
            if digest not in catalog_text:
                violations.append(f"Windows/src/models/catalog.rs ({windows_id}): sha256 {digest} missing vs {manifest_name}")

    if ios_engine.is_file() and "CohereTranscribe2NanoManifest.swift" in manifests:
        ios_text = ios_engine.read_text(encoding="utf-8", errors="replace")
        ios_no_underscores = re.sub(r"(?<=\d)_(?=\d)", "", ios_text)
        repo, rev, entries = manifests["CohereTranscribe2NanoManifest.swift"]
        rel_path, size, digest = entries[0]
        expected_url = f"https://huggingface.co/{repo}/resolve/{rev}/{rel_path}"
        if expected_url not in ios_text:
            violations.append(f"iOS CohereTranscribe2NanoMobileEngine.swift: URL drifted from CohereTranscribe2NanoManifest.swift ({expected_url})")
        if str(size) not in ios_no_underscores:
            violations.append(f"iOS CohereTranscribe2NanoMobileEngine.swift: size {size} missing vs CohereTranscribe2NanoManifest.swift")
        if digest not in ios_text:
            violations.append(f"iOS CohereTranscribe2NanoMobileEngine.swift: sha256 {digest} missing vs CohereTranscribe2NanoManifest.swift")

    return violations


def check_repo(root: Path = REPO_ROOT) -> list[str]:
    violations: list[str] = []
    violations.extend(check_no_sparkle_or_star_icons(root))
    violations.extend(check_instant_tooltips(root))
    violations.extend(check_keyboard_shortcuts_no_bundle_module(root))
    violations.extend(check_release_entitlements(root))
    violations.extend(check_ios_app_group_and_keyboard(root))
    violations.extend(check_no_electron_telemetry(root))
    violations.extend(check_dictation_quality_contract(root))
    violations.extend(check_qwen3_vendor_invariants(root))
    violations.extend(check_cross_platform_bridge_contract(root))
    violations.extend(check_no_developer_home_paths(root))
    violations.extend(check_no_broken_doc_references(root))
    violations.extend(check_posthog_queries_no_raw_text_fields(root))
    violations.extend(check_indicator_clips(root))
    violations.extend(check_model_manifest_and_mirror_invariants(root))
    violations.extend(check_complexity_ratchet(root))
    return violations


def check_complexity_ratchet(root: Path) -> list[str]:
    """Per-file Swift/WebUI anti-slop counts may only go down (scripts/complexity_ratchet.py)."""
    return complexity_ratchet.check(root)


def main(argv: list[str] | None = None, root: Path = REPO_ROOT) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--update-baseline",
        action="store_true",
        help=f"rewrite {complexity_ratchet.BASELINE_REL_PATH} from the current tree (lower only)",
    )
    parser.add_argument(
        "--allow-increase",
        action="store_true",
        help="with --update-baseline, also accept higher counts and new files over the limits",
    )
    args = parser.parse_args(argv)

    if args.update_baseline:
        written, messages = complexity_ratchet.update_baseline(
            root, allow_increase=args.allow_increase
        )
        print("Complexity baseline diff:")
        for line in messages:
            print(line)
        if not written:
            return 1
        print(f"Wrote {complexity_ratchet.BASELINE_REL_PATH}.")
        for line in complexity_ratchet.summary_lines(complexity_ratchet.measure_repo(root)):
            print(line)
        return 0
    if args.allow_increase:
        parser.error("--allow-increase requires --update-baseline")

    violations = check_repo(root)
    if violations:
        print(f"Repository invariant check FAILED ({len(violations)} violation(s)):", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        if any(v.startswith("complexity ratchet:") for v in violations):
            print(
                "  Lower the counts, or if the increase is deliberate run\n"
                "  `python3 scripts/check_repo_invariants.py --update-baseline --allow-increase`"
                " and commit the baseline diff.",
                file=sys.stderr,
            )
        return 1
    print("Repository invariant check passed (15 rule groups, 0 violations).")
    measured = complexity_ratchet.measure_repo(root)
    print("Complexity totals:")
    for line in complexity_ratchet.summary_lines(measured):
        print(line)
    baseline = complexity_ratchet.load_baseline(root)
    if baseline is not None:
        improved = complexity_ratchet.improvements(measured, baseline)
        if improved:
            print(
                f"  {improved} count(s) dropped below the baseline; lock them in with "
                "`python3 scripts/check_repo_invariants.py --update-baseline`."
            )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
