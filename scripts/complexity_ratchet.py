#!/usr/bin/env python3
"""Complexity ratchet: per-file anti-slop counts may only go down.

Counts a fixed set of metrics for every production Swift file under
`Sources/Resonant` and every production WebUI file under `WebUI/src` (tests
excluded), and compares them with the committed baseline in
`scripts/complexity_baseline.json`.

The check fails when:
  * a file already in the baseline has a higher count for any metric,
  * a file not in the baseline exceeds the new-file limits (`NEW_FILE_LIMITS`),
  * the total of any metric across a language grows.

`check_repo_invariants.py --update-baseline` rewrites the baseline. It refuses to
raise any count (or add a file over the new-file limits) unless
`--allow-increase` is passed, so every increase is an explicit, reviewable diff.

Comments and string literals are blanked before counting code metrics; the
review-round metric (`Round 3`, `P0`, `P1`) is counted on comment text only.
"""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterable

BASELINE_REL_PATH = "scripts/complexity_baseline.json"
NEW_FILE_MAX_LINES = 1500

# --------------------------------------------------------------------------- lexer

_BLANK_RE = re.compile(r"[^\n]")


def _blank(text: str) -> str:
    return _BLANK_RE.sub(" ", text)


@dataclass
class _Frame:
    kind: str  # "code" or "string"
    # code frames inside an interpolation close on `closer` at depth 0
    closer: str | None = None
    opener: str | None = None
    depth: int = 0
    # string frames
    quote: str = '"'
    hashes: str = ""
    multiline: bool = False
    template: bool = False


_SWIFT_CODE_RE = re.compile(r'//|/\*|#*"|[(){}]')
_TS_CODE_RE = re.compile(r"//|/\*|[\"'`]|[(){}/]")
# A `/` after one of these (or a keyword below) starts a regex literal, not a division.
_TS_REGEX_PREV_CHARS = set("(,=:[!&|?{};+-*%~^>")
_TS_REGEX_PREV_WORD_RE = re.compile(
    r"\b(?:return|typeof|case|do|else|in|of|new|delete|void|throw|yield|await)$"
)
_TS_REGEX_BODY_RE = re.compile(r"/(?:\\.|\[(?:\\.|[^\]\\\n])*\]|[^/\\\[\n])+/[a-z]*")
_TS_STRING_RE = re.compile(r"\\|\n|[\"']")
_TS_TEMPLATE_RE = re.compile(r"\\|`|\$\{")


def lex_source(text: str, lang: str) -> tuple[str, str]:
    """Split source into (code, comments), each the same shape as `text`.

    `code` keeps code and string delimiters with comment and string contents
    blanked to spaces. `comments` keeps only comment text. Newlines are kept in
    both so line numbers line up. `lang` is "swift" or "ts".

    Handles Swift nested block comments, multi-line and raw (`#"..."#`) strings
    and `\\( )` interpolation, TS template literals with `${ }`, and TS regex
    literals (usual previous-token heuristic). Single-line strings end at a
    newline so a stray apostrophe in JSX text cannot swallow the rest of the file.
    """
    if lang not in {"swift", "ts"}:
        raise ValueError(f"unknown lang {lang!r}")
    code: list[str] = []
    comments: list[str] = []
    tail = ""  # last significant code characters, for the TS regex heuristic

    def emit_code(segment: str) -> None:
        nonlocal tail
        code.append(segment)
        comments.append(_blank(segment))
        if segment.strip():
            tail = (tail + segment).rstrip()[-16:]

    def emit_comment(segment: str) -> None:
        code.append(_blank(segment))
        comments.append(segment)

    def emit_string(segment: str) -> None:
        blank = _blank(segment)
        code.append(blank)
        comments.append(blank)

    stack: list[_Frame] = [_Frame("code")]
    i = 0
    n = len(text)
    while i < n:
        frame = stack[-1]
        if frame.kind == "code":
            match = (_SWIFT_CODE_RE if lang == "swift" else _TS_CODE_RE).search(text, i)
            if match is None:
                emit_code(text[i:])
                break
            start = match.start()
            if start > i:
                emit_code(text[i:start])
            token = match.group(0)
            i = start
            if token == "//":
                end = text.find("\n", i)
                end = n if end == -1 else end
                emit_comment(text[i:end])
                i = end
            elif token == "/*":
                i = _consume_block_comment(text, i, nested=(lang == "swift"), emit=emit_comment)
            elif token == "/":
                regex = _TS_REGEX_BODY_RE.match(text, i) if _ts_regex_allowed(tail) else None
                if regex is not None:
                    body_end = regex.group(0).rindex("/")
                    emit_code("/")
                    emit_string(regex.group(0)[1:body_end])
                    emit_code(regex.group(0)[body_end:])
                    i = regex.end()
                else:
                    emit_code("/")
                    i += 1
            elif token in "(){}":
                emit_code(token)
                i += 1
                if frame.closer is not None:
                    if token == frame.opener:
                        frame.depth += 1
                    elif token == frame.closer:
                        if frame.depth == 0:
                            stack.pop()
                        else:
                            frame.depth -= 1
            elif lang == "swift":  # #*"
                hashes = token[:-1]
                multiline = text.startswith('"""', start + len(hashes))
                delim = hashes + ('"""' if multiline else '"')
                emit_code(delim)
                i = start + len(delim)
                stack.append(_Frame("string", quote='"', hashes=hashes, multiline=multiline))
            elif token == "`":
                emit_code(token)
                i += 1
                stack.append(_Frame("string", quote="`", template=True, multiline=True))
            else:  # ' or "
                emit_code(token)
                i += 1
                stack.append(_Frame("string", quote=token))
        elif lang == "swift":
            i = _swift_string_step(text, i, frame, stack, emit_code, emit_string)
        else:
            i = _ts_string_step(text, i, frame, stack, emit_code, emit_string)
    return "".join(code), "".join(comments)


def _ts_regex_allowed(tail: str) -> bool:
    if not tail:
        return True
    return tail[-1] in _TS_REGEX_PREV_CHARS or _TS_REGEX_PREV_WORD_RE.search(tail) is not None


def _consume_block_comment(
    text: str, i: int, *, nested: bool, emit: Callable[[str], None]
) -> int:
    depth = 0
    j = i
    n = len(text)
    while j < n:
        if text.startswith("/*", j):
            depth += 1
            j += 2
            if not nested and depth > 1:
                depth = 1
        elif text.startswith("*/", j):
            depth -= 1
            j += 2
            if depth == 0:
                break
        else:
            j += 1
    emit(text[i:j])
    return j


def _swift_string_step(
    text: str,
    i: int,
    frame: _Frame,
    stack: list[_Frame],
    emit_code: Callable[[str], None],
    emit_string: Callable[[str], None],
) -> int:
    closer = ('"""' if frame.multiline else '"') + frame.hashes
    escape = "\\" + frame.hashes
    pattern = re.escape(closer) + "|" + re.escape(escape)
    if not frame.multiline:
        pattern += r"|\n"
    match = re.compile(pattern).search(text, i)
    if match is None:
        emit_string(text[i:])
        return len(text)
    start = match.start()
    if start > i:
        emit_string(text[i:start])
    token = match.group(0)
    if token == "\n":  # unterminated single-line string: recover
        stack.pop()
        return start
    if token == closer:
        emit_code(token)
        stack.pop()
        return start + len(token)
    after = start + len(escape)
    if after < len(text) and text[after] == "(":
        emit_code(text[start : after + 1])
        stack.append(_Frame("code", closer=")", opener="("))
        return after + 1
    emit_string(text[start : after + 1])
    return after + 1


def _ts_string_step(
    text: str,
    i: int,
    frame: _Frame,
    stack: list[_Frame],
    emit_code: Callable[[str], None],
    emit_string: Callable[[str], None],
) -> int:
    match = (_TS_TEMPLATE_RE if frame.template else _TS_STRING_RE).search(text, i)
    if match is None:
        emit_string(text[i:])
        return len(text)
    start = match.start()
    if start > i:
        emit_string(text[i:start])
    token = match.group(0)
    if token == "\\":
        emit_string(text[start : start + 2])
        return start + 2
    if token == "\n":
        stack.pop()
        return start
    if token == "${":
        emit_code(token)
        stack.append(_Frame("code", closer="}", opener="{"))
        return start + 2
    if token == frame.quote:
        emit_code(token)
        stack.pop()
        return start + 1
    emit_string(token)  # the other quote character inside a string
    return start + 1


# ------------------------------------------------------------------------ metrics


def _count(pattern: re.Pattern[str]) -> Callable[[str, str], int]:
    return lambda code, _comments: len(pattern.findall(code))


def _lines_with_chained(pattern: re.Pattern[str]) -> Callable[[str, str], int]:
    def count(code: str, _comments: str) -> int:
        return sum(1 for line in code.splitlines() if len(pattern.findall(line)) >= 2)

    return count


_SWIFT_BRANCH_RE = re.compile(r"(?<![#\w])(?:if|guard|switch|case|else|catch)\b|\?\?")
_SWIFT_NIL_COALESCE_RE = re.compile(r"\?\?")
_REVIEW_ROUND_RE = re.compile(r"\bRound \d+\b|\bP[01]\b")

SWIFT_METRICS: dict[str, Callable[[str, str], int]] = {
    "branches": _count(_SWIFT_BRANCH_RE),
    "try_optional": _count(re.compile(r"\btry\?")),
    "unchecked_sendable": _count(re.compile(r"@unchecked\s+Sendable\b")),
    "for_testing": _count(re.compile(r"\b\w*ForTesting\b")),
    "optional_bool": _count(re.compile(r"\bBool\?")),
    "chained_nil_coalescing": _lines_with_chained(_SWIFT_NIL_COALESCE_RE),
    "string_any_dict": _count(re.compile(r"\[\s*String\s*:\s*Any\s*\]")),
    "force_cast": _count(re.compile(r"\bas!")),
    "force_try": _count(re.compile(r"\btry!")),
    "review_round_comments": lambda _code, comments: len(_REVIEW_ROUND_RE.findall(comments)),
}

# `import { a as b }`, `import * as ns`, `export { a as b }` are renames, not assertions.
_TS_IMPORT_EXPORT_RE = re.compile(
    r"\b(?:import|export)\s+(?:type\s+)?(?:\w+\s*,\s*)?(?:\*\s+as\s+\w+|\{[^}]*\})"
)
_TS_AS_RE = re.compile(r"\bas\s+(?!const\b)(?=[\w{(\[\"'`])")
_TS_NON_NULL_RE = re.compile(r"(?<=[\w)\]])!(?=[.)\[,;])")
_TS_NIL_COALESCE_RE = re.compile(r"\?\?(?!=)")
_TS_SWALLOWED_CATCH_RE = re.compile(r"\.catch\(\s*(?:\(\s*\)|\(\s*_\w*\s*\)|_\w*)\s*=>")
_TS_USE_STATE_RE = re.compile(r"\buseState\s*[<(]")
_TS_ANY_RE = re.compile(r"(?:[:<,|&(]|\bas)\s*any\b(?=\s*(?:[\[\]>),;=|&]|$))", re.MULTILINE)


def _ts_as_assertions(code: str, _comments: str) -> int:
    return len(_TS_AS_RE.findall(_TS_IMPORT_EXPORT_RE.sub(" ", code)))


WEBUI_METRICS: dict[str, Callable[[str, str], int]] = {
    "as_assertions": _ts_as_assertions,
    "non_null_assertions": _count(_TS_NON_NULL_RE),
    "chained_nil_coalescing": _lines_with_chained(_TS_NIL_COALESCE_RE),
    "swallowed_catch": _count(_TS_SWALLOWED_CATCH_RE),
    "use_state": _count(_TS_USE_STATE_RE),
    "any": _count(_TS_ANY_RE),
}


@dataclass(frozen=True)
class Scope:
    name: str
    rel_dir: str
    exts: frozenset[str]
    lang: str
    metrics: dict[str, Callable[[str, str], int]]
    # metrics a brand-new file may not have at all (lines/branches are not listed)
    zero_for_new_files: tuple[str, ...]

    @property
    def metric_names(self) -> tuple[str, ...]:
        return ("lines", *self.metrics)


SCOPES: tuple[Scope, ...] = (
    Scope(
        name="swift",
        rel_dir="Sources/Resonant",
        exts=frozenset({".swift"}),
        lang="swift",
        metrics=SWIFT_METRICS,
        zero_for_new_files=tuple(m for m in SWIFT_METRICS if m != "branches"),
    ),
    Scope(
        name="webui",
        rel_dir="WebUI/src",
        exts=frozenset({".ts", ".tsx"}),
        lang="ts",
        metrics=WEBUI_METRICS,
        # useState is legitimate in new components; the per-file count still ratchets.
        zero_for_new_files=tuple(m for m in WEBUI_METRICS if m != "use_state"),
    ),
)

_SKIP_DIRS = {".git", ".build", "node_modules", "__tests__", "__pycache__", "dist"}


def _iter_scope_files(root: Path, scope: Scope) -> Iterable[Path]:
    base = root / scope.rel_dir
    if not base.exists():
        return
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in _SKIP_DIRS)
        for fname in sorted(filenames):
            path = Path(dirpath) / fname
            if path.suffix not in scope.exts:
                continue
            if fname.endswith((".d.ts", ".test.ts", ".test.tsx")):
                continue
            yield path


def measure_text(text: str, scope: Scope) -> dict[str, int]:
    code, comments = lex_source(text, scope.lang)
    counts = {"lines": len(text.splitlines())}
    for name, fn in scope.metrics.items():
        counts[name] = fn(code, comments)
    return counts


Measurements = dict[str, dict[str, dict[str, int]]]  # scope -> file -> metric -> count


# (scope, file text) -> counts, so one CLI run that checks and then prints
# totals lexes each file once.
_MEASURE_CACHE: dict[tuple[str, str], dict[str, int]] = {}


def measure_repo(root: Path) -> Measurements:
    result: Measurements = {}
    for scope in SCOPES:
        files: dict[str, dict[str, int]] = {}
        for path in _iter_scope_files(root, scope):
            text = path.read_text(encoding="utf-8", errors="replace")
            key = (scope.name, text)
            if key not in _MEASURE_CACHE:
                _MEASURE_CACHE[key] = measure_text(text, scope)
            files[path.relative_to(root).as_posix()] = dict(_MEASURE_CACHE[key])
        result[scope.name] = files
    return result


def totals(files: dict[str, dict[str, int]], scope: Scope) -> dict[str, int]:
    return {m: sum(c.get(m, 0) for c in files.values()) for m in scope.metric_names}


# ----------------------------------------------------------------------- baseline


def load_baseline(root: Path) -> Measurements | None:
    path = root / BASELINE_REL_PATH
    if not path.exists():
        return None
    data = json.loads(path.read_text(encoding="utf-8"))
    return {scope.name: data.get(scope.name, {}) for scope in SCOPES}


def render_baseline(measured: Measurements) -> str:
    """One file per line so concurrent PRs rarely conflict and diffs stay readable."""
    out = ["{"]
    scope_names = [s.name for s in SCOPES]
    for si, scope in enumerate(SCOPES):
        files = measured.get(scope.name, {})
        out.append(f'  "{scope.name}": {{')
        names = sorted(files)
        for fi, rel in enumerate(names):
            counts = {m: files[rel].get(m, 0) for m in scope.metric_names}
            comma = "," if fi < len(names) - 1 else ""
            out.append(f"    {json.dumps(rel)}: {json.dumps(counts, separators=(', ', ': '))}{comma}")
        out.append("  }" + ("," if si < len(scope_names) - 1 else ""))
    out.append("}")
    return "\n".join(out) + "\n"


def new_file_violations(scope: Scope, rel: str, counts: dict[str, int]) -> list[str]:
    problems: list[str] = []
    if counts.get("lines", 0) > NEW_FILE_MAX_LINES:
        problems.append(
            f"{rel}: new file has {counts['lines']} lines (max {NEW_FILE_MAX_LINES})"
        )
    for metric in scope.zero_for_new_files:
        if counts.get(metric, 0) > 0:
            problems.append(f"{rel}: new file has {metric}={counts[metric]} (new files must have 0)")
    return problems


def compare(measured: Measurements, baseline: Measurements) -> list[str]:
    """Return ratchet violations (empty when nothing grew)."""
    violations: list[str] = []
    for scope in SCOPES:
        current = measured.get(scope.name, {})
        base = baseline.get(scope.name, {})
        for rel, counts in sorted(current.items()):
            if rel not in base:
                violations.extend(new_file_violations(scope, rel, counts))
                continue
            for metric in scope.metric_names:
                now, before = counts.get(metric, 0), base[rel].get(metric, 0)
                if now > before:
                    violations.append(f"{rel}: {metric} {now} > baseline {before}")
        now_totals, base_totals = totals(current, scope), totals(base, scope)
        for metric in scope.metric_names:
            if now_totals[metric] > base_totals[metric]:
                violations.append(
                    f"{scope.name} total {metric} {now_totals[metric]} > baseline {base_totals[metric]}"
                )
    return violations


def improvements(measured: Measurements, baseline: Measurements) -> int:
    """Number of (file, metric) counts that dropped below the baseline, plus deleted files."""
    count = 0
    for scope in SCOPES:
        current = measured.get(scope.name, {})
        for rel, base_counts in baseline.get(scope.name, {}).items():
            if rel not in current:
                count += 1
                continue
            count += sum(
                1 for m in scope.metric_names if current[rel].get(m, 0) < base_counts.get(m, 0)
            )
    return count


def describe_diff(measured: Measurements, baseline: Measurements) -> list[str]:
    lines: list[str] = []
    for scope in SCOPES:
        current = measured.get(scope.name, {})
        base = baseline.get(scope.name, {})
        for rel in sorted(set(current) | set(base)):
            if rel not in base:
                lines.append(f"  + {rel} (new)")
                continue
            if rel not in current:
                lines.append(f"  - {rel} (removed)")
                continue
            changes = [
                f"{m} {base[rel].get(m, 0)}->{current[rel].get(m, 0)}"
                for m in scope.metric_names
                if base[rel].get(m, 0) != current[rel].get(m, 0)
            ]
            if changes:
                lines.append(f"  ~ {rel}: {', '.join(changes)}")
        bt, ct = totals(base, scope), totals(current, scope)
        changed = [f"{m} {bt[m]}->{ct[m]}" for m in scope.metric_names if bt[m] != ct[m]]
        if changed:
            lines.append(f"  {scope.name} totals: {', '.join(changed)}")
    return lines


def summary_lines(measured: Measurements) -> list[str]:
    lines = []
    for scope in SCOPES:
        files = measured.get(scope.name, {})
        t = totals(files, scope)
        rendered = ", ".join(f"{m}={t[m]}" for m in scope.metric_names)
        lines.append(f"  {scope.name} ({len(files)} files): {rendered}")
    return lines


def check(root: Path) -> list[str]:
    baseline = load_baseline(root)
    if baseline is None:
        return [
            f"complexity ratchet: {BASELINE_REL_PATH} is missing; "
            "run `python3 scripts/check_repo_invariants.py --update-baseline --allow-increase`"
        ]
    return [f"complexity ratchet: {v}" for v in compare(measure_repo(root), baseline)]


def update_baseline(root: Path, *, allow_increase: bool) -> tuple[bool, list[str]]:
    """Rewrite the baseline. Returns (written, messages)."""
    measured = measure_repo(root)
    baseline = load_baseline(root) or {scope.name: {} for scope in SCOPES}
    messages = describe_diff(measured, baseline) or ["  (no changes)"]
    increases = compare(measured, baseline)
    if increases and not allow_increase:
        messages.append("Refusing to raise the baseline without --allow-increase:")
        messages.extend(f"  ! {v}" for v in increases)
        return False, messages
    path = root / BASELINE_REL_PATH
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(render_baseline(measured), encoding="utf-8")
    return True, messages
