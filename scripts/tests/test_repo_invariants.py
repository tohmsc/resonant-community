#!/usr/bin/env python3
"""Tests for scripts/check_repo_invariants.py including negative fixture checks."""

from __future__ import annotations

import json
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import check_repo_invariants as invariants  # noqa: E402


class RepoInvariantsTests(unittest.TestCase):
    def test_real_repository_passes_all_invariants(self) -> None:
        violations = invariants.check_repo(REPO_ROOT)
        self.assertEqual(violations, [], f"Unexpected repo violations: {violations}")

    def test_rejects_sparkle_and_star_icons(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tsx = root / "WebUI/src/Sample.tsx"
            tsx.parent.mkdir(parents=True)
            tsx.write_text('export const x = () => <span>✨</span>;\n', encoding="utf-8")

            swift = root / "Sources/Resonant/Sample.swift"
            swift.parent.mkdir(parents=True)
            swift.write_text('let img = Image(systemName: "sparkles")\n', encoding="utf-8")

            icons = root / "WebUI/src/components/Icons.tsx"
            icons.parent.mkdir(parents=True, exist_ok=True)
            icons.write_text('export const Icons = { star: () => null };\n', encoding="utf-8")

            violations = invariants.check_no_sparkle_or_star_icons(root)
            joined = "\n".join(violations)
            self.assertIn("banned sparkle/star glyph", joined)
            self.assertIn("banned sparkle/star SF Symbol", joined)
            self.assertIn("banned icon key 'star'", joined)

    def test_rejects_delayed_tooltips_across_stacks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tsx = root / "WebUI/src/Comp.tsx"
            tsx.parent.mkdir(parents=True)
            tsx.write_text(
                'export const C = () => <Tooltip.Trigger render={<button />} />;\n',
                encoding="utf-8",
            )
            tips = root / "WebUI/src/tips.ts"
            tips.write_text("setTimeout(() => {}, 250);\n", encoding="utf-8")

            css = root / "WebUI/src/styles.css"
            css.write_text(".tip { transition-delay: 200ms; }\n", encoding="utf-8")

            visuals = root / "Sources/Resonant/Notch/OriginalNotchVisuals.swift"
            visuals.parent.mkdir(parents=True)
            visuals.write_text(
                "final class FloatingTooltipPresenter {\n"
                "    func show(title: String) {\n"
                "        Task.sleep(for: .milliseconds(200))\n"
                "    }\n"
                "}\n",
                encoding="utf-8",
            )

            violations = invariants.check_instant_tooltips(root)
            joined = "\n".join(violations)
            self.assertIn("delay={0}", joined)
            self.assertIn("tips.ts", joined)
            self.assertIn("sets non-zero delay (200ms)", joined)
            self.assertIn("FloatingTooltipPresenter.show", joined)

    def test_rejects_keyboard_shortcuts_bundle_module(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ks = root / "Vendor/KeyboardShortcuts/Sources/KeyboardShortcuts/Bad.swift"
            ks.parent.mkdir(parents=True)
            ks.write_text('let b = Bundle.module\n', encoding="utf-8")
            violations = invariants.check_keyboard_shortcuts_no_bundle_module(root)
            self.assertEqual(len(violations), 1)
            self.assertIn(".module", violations[0])

    def test_rejects_get_task_allow_in_release_entitlements(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ent = root / "Sources/Resonant/Resources/Resonant.entitlements"
            ent.parent.mkdir(parents=True)
            ent.write_bytes(
                plistlib.dumps(
                    {
                        "com.apple.security.get-task-allow": True,
                        "com.apple.security.device.audio-input": True,
                        "com.apple.security.personal-information.calendars": True,
                        "com.apple.security.network.client": True,
                    }
                )
            )
            violations = invariants.check_release_entitlements(root)
            self.assertTrue(any("get-task-allow" in v for v in violations))

    def test_rejects_ios_app_group_mismatch_and_keyboard_open_url(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_ent = root / "iOS/ResonantMobile/ResonantMobile/ResonantMobile.entitlements"
            kbd_ent = root / "iOS/ResonantMobile/ResonantKeyboard/ResonantKeyboard.entitlements"
            ipc = root / "iOS/ResonantMobile/Shared/SharedDictationIPC.swift"
            kbd_vc = root / "iOS/ResonantMobile/ResonantKeyboard/KeyboardViewController.swift"
            for p in (app_ent, kbd_ent, ipc, kbd_vc):
                p.parent.mkdir(parents=True, exist_ok=True)
            app_ent.write_bytes(
                plistlib.dumps({"com.apple.security.application-groups": ["group.a"]})
            )
            kbd_ent.write_bytes(
                plistlib.dumps({"com.apple.security.application-groups": ["group.b"]})
            )
            ipc.write_text('enum SharedDictationConstants { static let appGroupID = "group.a" }\n', encoding="utf-8")
            kbd_vc.write_text('let _ = UIApplication.shared.openURL(url)\n', encoding="utf-8")

            violations = invariants.check_ios_app_group_and_keyboard(root)
            joined = "\n".join(violations)
            self.assertIn("App Group mismatch", joined)
            self.assertIn("openURL", joined)

    def test_rejects_electron_resonant_telemetry_but_allows_explicit_denylists(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad = root / "scripts/bad.py"
            bad.parent.mkdir(parents=True)
            bad.write_text('PROJECT = "electron-resonant"\n', encoding="utf-8")

            good = root / "scripts/good.py"
            good.write_text(
                'FORBIDDEN_PROJECTS = {"electron-resonant", "electron_resonant"}\n'
                'def check(p):\n'
                '    if p == "electron-resonant":\n'
                '        errors.append("deprecated")\n',
                encoding="utf-8",
            )

            violations = invariants.check_no_electron_telemetry(root)
            self.assertEqual(len(violations), 1)
            self.assertIn("bad.py", violations[0])
            self.assertIn("electron-resonant", violations[0])

    def test_rejects_dictation_quality_contract_regressions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pipe = root / "Sources/Resonant/Analytics/DictationQualityPipeline.swift"
            mgr = root / "Sources/Resonant/Analytics/AnalyticsManager.swift"
            cleanup_pipe = root / "Sources/Resonant/Cloud/DictationCleanupPipeline.swift"
            bad_script = root / "scripts/bad_quality.py"
            good_script = root / "scripts/good_quality.py"
            for p in (pipe, mgr, cleanup_pipe, bad_script, good_script):
                p.parent.mkdir(parents=True, exist_ok=True)

            pipe.write_text('let props = ["schema_version": 3]\n', encoding="utf-8")
            mgr.write_text(
                'private static let maxDictationQualityProperties = 80\n'
                'private static let aggregateEventBasePropertyKeys: Set<String> = ["analytics_source", "install_id"]\n'
                'private static let dictationQualityPropertyKeys: Set<String> = aggregateEventBasePropertyKeys.union(["readback_status"])\n',
                encoding="utf-8",
            )
            cleanup_pipe.write_text(
                'let trace = DictationQualityTrace.Cleanup(path: resolved.engineLabel)\n',
                encoding="utf-8",
            )
            bad_script.write_text('Q = "SELECT * FROM events WHERE event = \'dictation_quality_v1\'"\n', encoding="utf-8")
            good_script.write_text(
                'Q = "WHERE event = \'dictation_quality_v1\' AND analytics_source = \'resonant_swift\' AND schema_version = 4 AND quality_evaluable = true"\n',
                encoding="utf-8",
            )

            violations = invariants.check_dictation_quality_contract(root)
            joined = "\n".join(violations)
            self.assertIn('"schema_version": 4', joined)
            self.assertIn("128", joined)
            self.assertIn("install_id", joined)
            self.assertIn("resolved.engineLabel", joined)
            self.assertIn("bad_quality.py", joined)
            self.assertNotIn("good_quality.py", joined)

    def test_rejects_qwen3_vendor_regressions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            qwen_dir = root / "Sources/Resonant/Models/Qwen3"
            qwen_dir.mkdir(parents=True)
            (qwen_dir / "Bad.swift").write_text(
                "public struct Foo {}\nlet x = DownloadUtils.fetch()\nlet r = Repo(id: \"a\")\n",
                encoding="utf-8",
            )
            violations = invariants.check_qwen3_vendor_invariants(root)
            joined = "\n".join(violations)
            self.assertIn("Apache License 2.0", joined)
            self.assertIn("internal, not public", joined)
            self.assertIn("DownloadUtils", joined)
            self.assertIn("Repo downloader", joined)

    def test_rejects_cross_platform_bridge_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ts = root / "WebUI/src/bridge.ts"
            sw = root / "Sources/Resonant/UI/WebMain/WebUIBridge.swift"
            rs = root / "Windows/src/ui/bridge.rs"
            for p in (ts, sw, rs):
                p.parent.mkdir(parents=True, exist_ok=True)
            ts.write_text(
                'export const BRIDGE_METHODS = ["app.ready", "extra.ts"] as const;\n'
                'export const PUSH_EVENTS = ["feed.changed"] as const;\n',
                encoding="utf-8",
            )
            sw.write_text(
                'enum RPCMethod: String {\n    case appReady = "app.ready"\n}\n'
                'func send() { push("feed.changed"); push("extra.swift") }\n',
                encoding="utf-8",
            )
            rs.write_text(
                'pub const SUPPORTED_BRIDGE_METHODS: [&str; 1] = ["app.ready"];\n'
                'pub const SUPPORTED_PUSH_EVENTS: [&str; 1] = ["feed.changed"];\n',
                encoding="utf-8",
            )
            violations = invariants.check_cross_platform_bridge_contract(root)
            joined = "\n".join(violations)
            self.assertIn("TS vs Swift RPC methods drifted", joined)
            self.assertIn("TS vs Rust RPC methods drifted", joined)
            self.assertIn("TS vs Swift push events drifted", joined)

    def test_rejects_home_paths_broken_doc_refs_and_raw_posthog_pii(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            literal_swift = root / "Sources/Resonant/Literal.swift"
            literal_swift.parent.mkdir(parents=True)
            literal_swift.write_text('let path = "/Users/' + 'tms/repo"\n', encoding="utf-8")

            bad_script = root / "scripts/bad_doc.py"
            bad_script.parent.mkdir(parents=True)
            bad_script.write_text("# See DEV_LOG.md\n", encoding="utf-8")

            posthog = root / "scripts/setup_posthog_analytics.py"
            posthog.write_text(
                '"""Docstring mentions transcript safely."""\n'
                'Q = "SELECT properties.transcript FROM events"\n',
                encoding="utf-8",
            )

            self.assertTrue(invariants.check_no_developer_home_paths(root))
            self.assertTrue(invariants.check_no_broken_doc_references(root))
            self.assertTrue(invariants.check_posthog_queries_no_raw_text_fields(root))


    def _clip_fixture(self, root: Path) -> tuple[Path, Path, dict]:
        """A one-clip manifest that passes, built the way encode.py writes it."""
        clipsource = invariants._indicator_clipsource()
        for rel in clipsource.SOURCE_FILES:
            path = root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("// view\n", encoding="utf-8")
        indicators = root / clipsource.INDICATORS_DIR
        indicators.mkdir(parents=True)
        digest = clipsource.source_hash(root)
        themes = {}
        for theme in clipsource.THEMES:
            (indicators / f"pill.{theme}.png").write_bytes(b"p" * 100)
            (indicators / f"pill.{theme}.gif").write_bytes(b"g" * 200)
            themes[theme] = {"poster": f"pill.{theme}.png", "posterBytes": 100, "gif": f"pill.{theme}.gif", "gifBytes": 200}
        manifest = {
            "frameDelayCs": 3,
            "sourceHash": digest,
            "sourceFiles": list(clipsource.SOURCE_FILES),
            "clips": [{"id": "pill", "posterOnly": False, "sourceHash": digest, "themes": themes}],
        }
        manifest_path = root / clipsource.MANIFEST
        manifest_path.parent.mkdir(parents=True)
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        index = root / clipsource.BUNDLE_INDEX
        index.write_text("<html><img src=\"./indicators/pill.dark.gif\"></html>", encoding="utf-8")
        return indicators, manifest_path, manifest

    def test_indicator_clips_fixture_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._clip_fixture(root)
            self.assertEqual(invariants.check_indicator_clips(root), [])

    def test_indicator_clip_source_hash_ignores_crlf_checkouts(self) -> None:
        clipsource = invariants._indicator_clipsource()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._clip_fixture(root)
            source = root / clipsource.SOURCE_FILES[0]
            lf = source.read_bytes().replace(b"\r\n", b"\n") + b"struct Pill {}\nlet x = 1\n"
            source.write_bytes(lf)
            lf_digest = clipsource.source_hash(root)
            source.write_bytes(lf.replace(b"\n", b"\r\n"))  # what core.autocrlf=true checks out on Windows
            self.assertEqual(clipsource.source_hash(root), lf_digest)
            source.write_bytes(lf + b"// real change\n")
            self.assertNotEqual(clipsource.source_hash(root), lf_digest)

    def test_rejects_indicator_clip_drift_budgets_inlining_and_stale_sources(self) -> None:
        clipsource = invariants._indicator_clipsource()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            indicators, manifest_path, manifest = self._clip_fixture(root)
            (indicators / "pill.light.gif").unlink()                        # listed but missing
            (indicators / "ghost.dark.gif").write_bytes(b"x")               # on disk but not listed
            (indicators / "pill.dark.png").write_bytes(b"p" * (clipsource.POSTER_MAX_BYTES + 1))  # over budget, size drift
            (root / clipsource.BUNDLE_INDEX).write_text("<img src=\"data:image/gif;base64,R0lGOD\">", encoding="utf-8")
            (root / clipsource.SOURCE_FILES[0]).write_text("// the pill changed\n", encoding="utf-8")

            joined = "\n".join(invariants.check_indicator_clips(root))
            self.assertIn("pill.light.gif: listed in", joined)
            self.assertIn("ghost.dark.gif: not in", joined)
            self.assertIn("pill.dark.png: is", joined)
            self.assertIn("over its 40 KB budget", joined)
            self.assertIn("data:image/gif", joined)
            self.assertIn("sourceHash is stale", joined)
            self.assertIn("encode.py --accept", joined)

    def test_indicator_clip_accept_restamps_the_source_hash(self) -> None:
        sys.path.insert(0, str(SCRIPTS_DIR / "indicator_clips"))
        import encode  # noqa: E402

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, manifest_path, _ = self._clip_fixture(root)
            clipsource = invariants._indicator_clipsource()
            (root / clipsource.SOURCE_FILES[0]).write_text("// copy edit only\n", encoding="utf-8")
            self.assertTrue(any("stale" in v for v in invariants.check_indicator_clips(root)))
            self.assertEqual(encode.main(["--accept", "--root", str(root)]), 0)
            self.assertEqual(invariants.check_indicator_clips(root), [])
            stamped = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(stamped["clips"][0]["sourceHash"], stamped["sourceHash"])

    def test_indicator_clips_are_optional_for_other_trees(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(invariants.check_indicator_clips(Path(tmp)), [])

    def test_rejects_model_manifest_drift_and_load_from_cache_regressions(self) -> None:
        rev = "e964315c3683c5c767418452ccce0819f455ac11"
        sha = "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            models_dir = root / "Sources/Resonant/Models"
            models_dir.mkdir(parents=True)
            (models_dir / "CohereTranscribe2NanoManifest.swift").write_text(
                "// Generated by scripts/generate_model_manifest.py\n"
                'extension ModelFileManifest {\n'
                f'    static let cohereTranscribe2Nano = ModelFileManifest(\n'
                f'        repo: "handy-computer/cohere-transcribe-2.0-nano-gguf",\n'
                f'        revision: "{rev}",\n'
                '        files: [\n'
                f'            .init(path: "cohere-transcribe-2.0-nano-Q8_0.gguf", size: 527797280, sha256: "{sha}"),\n'
                "        ]\n"
                "    )\n"
                "}\n",
                encoding="utf-8",
            )
            (models_dir / "CohereTranscribe2Adapter.swift").write_text(
                "downloader.baseURLs = [ResumableModelDownloader.huggingFaceBaseURL]\n",
                encoding="utf-8",
            )
            store = root / "Sources/Resonant/Features/Meetings/Transcription/MeetingSharedModelStore.swift"
            store.parent.mkdir(parents=True)
            store.write_text("let m = try await AsrModels.loadFromCache(version: .v3)\n", encoding="utf-8")

            catalog_rs = root / "Windows/src/models/catalog.rs"
            catalog_rs.parent.mkdir(parents=True)
            catalog_rs.write_text(
                'DictationModelSpec { id: "cohere-transcribe-2-nano-q8", '
                'url: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/wrong/cohere.gguf", '
                'expected_bytes: 123, sha256: Some("deadbeef") }\n',
                encoding="utf-8",
            )

            ios = root / "iOS/ResonantMobile/ResonantMobile/Services/CohereTranscribe2NanoMobileEngine.swift"
            ios.parent.mkdir(parents=True)
            ios.write_text(
                'static let expectedSizeBytes: Int64 = 999\n'
                'static let expectedSHA256 = "deadbeef"\n'
                'static let downloadURL = URL(string: "https://huggingface.co/other")!\n',
                encoding="utf-8",
            )

            joined = "\n".join(invariants.check_model_manifest_and_mirror_invariants(root))
            self.assertIn("overriding baseURLs", joined)
            self.assertIn("AsrModels.loadLocal", joined)
            self.assertIn("Windows/src/models/catalog.rs", joined)
            self.assertIn("iOS CohereTranscribe2NanoMobileEngine.swift", joined)

            # Malformed SHA inside a multi-file manifest must fail instead of dropping that row.
            (models_dir / "BadManifest.swift").write_text(
                "// Generated by scripts/generate_model_manifest.py\n"
                "extension ModelFileManifest {\n"
                '    static let bad = ModelFileManifest(\n'
                '        repo: "org/repo",\n'
                f'        revision: "{rev}",\n'
                "        files: [\n"
                f'            .init(path: "good.bin", size: 10, sha256: "{sha}"),\n'
                '            .init(path: "bad.bin", size: 20, sha256: "not-hex"),\n'
                "        ]\n"
                "    )\n"
                "}\n",
                encoding="utf-8",
            )
            bad_joined = "\n".join(invariants.check_model_manifest_and_mirror_invariants(root))
            self.assertIn("BadManifest.swift", bad_joined)


if __name__ == "__main__":
    unittest.main()
