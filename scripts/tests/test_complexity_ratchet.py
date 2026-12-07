#!/usr/bin/env python3
"""Tests for the complexity ratchet (scripts/complexity_ratchet.py)."""

from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import check_repo_invariants as invariants  # noqa: E402
import complexity_ratchet as ratchet  # noqa: E402

SWIFT_SCOPE = next(s for s in ratchet.SCOPES if s.name == "swift")
WEBUI_SCOPE = next(s for s in ratchet.SCOPES if s.name == "webui")


def _write(root: Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def _run_main(root: Path, *argv: str) -> tuple[int, str]:
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = invariants.main(list(argv), root=root)
    return code, out.getvalue() + err.getvalue()


class LexerTests(unittest.TestCase):
    def test_swift_strips_comments_strings_and_keeps_interpolation_code(self) -> None:
        src = (
            'let a = "if x ?? y" // if guard ?? \n'
            "/* outer /* nested try? */ still comment as! */ let b = 1\n"
            'let c = "\\(d ?? e) and \\(f ?? "lit ?? x")"\n'
            'let r = #"raw "quoted" try! \\(not interp)"#\n'
            'let m = """\n  multi "line" try? \\(g ?? h)\n  """\n'
        )
        code, comments = ratchet.lex_source(src, "swift")
        self.assertEqual(len(code), len(src))
        self.assertEqual(code.count("\n"), src.count("\n"))
        self.assertNotIn("if x", code)
        self.assertNotIn("nested", code)
        self.assertNotIn("try!", code)
        self.assertNotIn("multi", code)
        self.assertIn("let b = 1", code)
        # interpolated expressions are code; the string inside them is not
        self.assertEqual(code.count("??"), 3)
        self.assertNotIn("lit", code)
        self.assertIn("if guard ??", comments)
        self.assertIn("nested try?", comments)

    def test_ts_strips_strings_templates_regex_and_jsx_apostrophes(self) -> None:
        src = (
            "const a = x / 2; const r = /a`b\\/[/]c/gi;\n"
            "const t = `x ${y ?? `in ?? tpl`} as Foo`;\n"
            "const j = <p>Don't stop</p>;\n"
            "const k = z as Bar; // as Baz\n"
        )
        code, comments = ratchet.lex_source(src, "ts")
        self.assertEqual(len(code), len(src))
        self.assertIn("x / 2", code)
        self.assertNotIn("a`b", code)
        self.assertIn("y ??", code)
        self.assertNotIn("tpl", code)
        self.assertNotIn("as Foo", code)
        # the apostrophe string ends at the newline instead of eating the next line
        self.assertIn("z as Bar", code)
        self.assertIn("as Baz", comments)


class MetricTests(unittest.TestCase):
    def test_swift_metrics(self) -> None:
        src = (
            "final class Box: @unchecked Sendable {\n"
            "    var flag: Bool?\n"
            "    var payload: [String: Any] = [:]\n"
            "    func resetForTesting() { _ = try? load(); _ = try! load() }\n"
            "    func pick() -> Int { a ?? b ?? 0 }\n"
            "    func cast(_ x: Any) -> Int { x as! Int }\n"
            "    func branch() { if a { } else if b { } ; guard c else { return } }\n"
            "    // Round 3: fixed per P0 review; P2 is fine\n"
            '    let s = "Round 4 P1 try? as! ??"\n'
            "#if DEBUG\n"
            "#endif\n"
            "}\n"
        )
        counts = ratchet.measure_text(src, SWIFT_SCOPE)
        self.assertEqual(counts["lines"], 12)
        self.assertEqual(counts["unchecked_sendable"], 1)
        self.assertEqual(counts["optional_bool"], 1)
        self.assertEqual(counts["string_any_dict"], 1)
        self.assertEqual(counts["for_testing"], 1)
        self.assertEqual(counts["try_optional"], 1)
        self.assertEqual(counts["force_try"], 1)
        self.assertEqual(counts["force_cast"], 1)
        self.assertEqual(counts["chained_nil_coalescing"], 1)
        self.assertEqual(counts["review_round_comments"], 2)
        # if, else, if, guard, else + two `??`; `#if` is not counted
        self.assertEqual(counts["branches"], 7)

    def test_webui_metrics(self) -> None:
        src = (
            'import { a as b } from "./x";\n'
            'import * as ns from "./y";\n'
            "export { c as d };\n"
            "const v = w as Foo;\n"
            "const k = [1] as const;\n"
            "const n = el!.value + fn(x!) + arr![0];\n"
            "const z = p ?? q ?? r;\n"
            "load().catch(() => undefined);\n"
            "load().catch((_err) => {});\n"
            "load().catch((err) => log(err));\n"
            "const [s, setS] = useState<number>(0); const [t] = useState(1);\n"
            "function f(x: any, y: Array<any>): any[] { return x as any; }\n"
            "const msg = <p>Pick any model, any time</p>;\n"
            "if (a !== b && !c) {}\n"
        )
        counts = ratchet.measure_text(src, WEBUI_SCOPE)
        self.assertEqual(counts["as_assertions"], 2)  # `w as Foo`, `x as any`
        self.assertEqual(counts["non_null_assertions"], 3)
        self.assertEqual(counts["chained_nil_coalescing"], 1)
        self.assertEqual(counts["swallowed_catch"], 2)
        self.assertEqual(counts["use_state"], 2)
        self.assertEqual(counts["any"], 4)


class RatchetTests(unittest.TestCase):
    def _repo(self, tmp: str) -> Path:
        root = Path(tmp)
        _write(root, "Sources/Resonant/A.swift", "let a = try? x()\nif a { }\n")
        _write(root, "WebUI/src/b.ts", "export const b = c as D;\n")
        _write(root, "WebUI/src/__tests__/ignored.test.ts", "const x = y as any as Z;\n")
        return root

    def test_missing_baseline_is_a_violation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self._repo(tmp)
            violations = ratchet.check(root)
            self.assertEqual(len(violations), 1)
            self.assertIn("missing", violations[0])

    def test_baseline_roundtrip_and_growth_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self._repo(tmp)
            code, out = _run_main(root, "--update-baseline")
            self.assertEqual(code, 1, out)  # first write adds files with slop
            self.assertIn("--allow-increase", out)
            code, out = _run_main(root, "--update-baseline", "--allow-increase")
            self.assertEqual(code, 0, out)
            baseline = json.loads((root / ratchet.BASELINE_REL_PATH).read_text())
            self.assertEqual(set(baseline["webui"]), {"WebUI/src/b.ts"})
            self.assertEqual(baseline["swift"]["Sources/Resonant/A.swift"]["try_optional"], 1)
            self.assertEqual(ratchet.check(root), [])

            # existing file grows a metric -> per-file and total violations
            _write(root, "Sources/Resonant/A.swift", "let a = try? x()\nlet b = try? y()\nif a { }\n")
            joined = "\n".join(ratchet.check(root))
            self.assertIn("Sources/Resonant/A.swift: try_optional 2 > baseline 1", joined)
            self.assertIn("swift total try_optional 2 > baseline 1", joined)
            self.assertIn("Sources/Resonant/A.swift: lines 3 > baseline 2", joined)

            # lowering-only update refuses, --allow-increase accepts
            code, out = _run_main(root, "--update-baseline")
            self.assertEqual(code, 1, out)
            self.assertIn("try_optional 1->2", out)
            with self.assertRaises(SystemExit):  # --allow-increase needs --update-baseline
                _run_main(root, "--allow-increase")

    def test_lowering_counts_passes_and_update_records_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self._repo(tmp)
            _run_main(root, "--update-baseline", "--allow-increase")
            _write(root, "Sources/Resonant/A.swift", "let a = x()\n")
            self.assertEqual(ratchet.check(root), [])
            measured = ratchet.measure_repo(root)
            baseline = ratchet.load_baseline(root)
            assert baseline is not None
            self.assertGreater(ratchet.improvements(measured, baseline), 0)
            code, out = _run_main(root, "--update-baseline")
            self.assertEqual(code, 0, out)
            baseline = json.loads((root / ratchet.BASELINE_REL_PATH).read_text())
            self.assertEqual(baseline["swift"]["Sources/Resonant/A.swift"]["try_optional"], 0)

    def test_new_file_limits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self._repo(tmp)
            _run_main(root, "--update-baseline", "--allow-increase")
            # remove the old file so totals stay flat; the new file alone must obey the limits
            (root / "Sources/Resonant/A.swift").unlink()
            _write(root, "Sources/Resonant/B.swift", "let a = try? x()\n" + "\n" * 1500)
            joined = "\n".join(ratchet.check(root))
            self.assertIn("new file has 1501 lines (max 1500)", joined)
            self.assertIn("new file has try_optional=1", joined)

            _write(root, "Sources/Resonant/B.swift", "if a { }\n")
            self.assertEqual(ratchet.check(root), [])

    def test_baseline_render_is_one_file_per_line(self) -> None:
        measured = {
            "swift": {"Sources/Resonant/A.swift": {"lines": 1}},
            "webui": {},
        }
        text = ratchet.render_baseline(measured)
        data = json.loads(text)
        self.assertEqual(data["swift"]["Sources/Resonant/A.swift"]["lines"], 1)
        self.assertEqual(data["swift"]["Sources/Resonant/A.swift"]["branches"], 0)
        self.assertEqual(len([l for l in text.splitlines() if "A.swift" in l]), 1)

    def test_real_repository_matches_committed_baseline(self) -> None:
        self.assertEqual(ratchet.check(REPO_ROOT), [])


if __name__ == "__main__":
    unittest.main()
