#!/usr/bin/env python3
"""Tests for macOS WebUI bundle packaging, launching, and Vite build config."""

from __future__ import annotations

from pathlib import Path
import re
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]


class PackagingScriptsTests(unittest.TestCase):
    def _read(self, rel_path: str) -> str:
        return (REPO_ROOT / rel_path).read_text(encoding="utf-8")

    def test_version_metadata_defines_shared_webui_bundle_finder(self) -> None:
        text = self._read("scripts/version_metadata.sh")
        self.assertIn("resonant_find_webui_index_in_bundle()", text)
        self.assertIn('"$bundle_dir/WebUIBundle/index.html"', text)
        self.assertIn('"$bundle_dir/Contents/Resources/WebUIBundle/index.html"', text)

    def test_package_app_validates_and_stages_webui_bundle_atomically(self) -> None:
        text = self._read("scripts/package_app.sh")

        # Fails fast if Sources/Resonant/WebUIBundle/index.html is missing/empty.
        self.assertIn("resonant_assert_source_webui_bundle", text)
        self.assertIn('"$ROOT_DIR/Sources/Resonant/WebUIBundle/index.html"', text)

        # Does not trust Xcode BUILT_PRODUCTS_DIR when Resonant_Resonant.bundle is missing or stale.
        self.assertIn('resonant_find_webui_index_in_bundle "${BUILT_PRODUCTS_DIR}/Resonant_Resonant.bundle"', text)
        self.assertIn('"$SOURCE_WEBUI_INDEX" -nt "$BUILT_WEBUI_INDEX"', text)

        # Recovers from stale SwiftPM incremental .copy("WebUIBundle") copies.
        self.assertIn('/bin/rm -rf "$SOURCE_PRODUCTS_DIR/Resonant_Resonant.bundle"', text)
        self.assertIn('swift build --configuration "$CONFIGURATION" >&2', text)

        # Installs cleanup and signal traps before creating temp files, and sweeps stale staging dirs.
        self.assertIn("cleanup_package_artifacts()", text)
        self.assertIn("handle_package_signal()", text)
        self.assertIn("trap cleanup_package_artifacts EXIT", text)
        self.assertIn("trap 'handle_package_signal TERM' TERM", text)
        self.assertLess(
            text.index("trap cleanup_package_artifacts EXIT"),
            text.index("mktemp"),
        )
        self.assertIn('"$APP_PARENT_DIR"/.Resonant.app.staging.*(N)', text)
        self.assertIn('"$APP_PARENT_DIR"/.Resonant.app.previous.*(N)', text)

        # Stages in a sibling directory and swaps atomically instead of deleting APP_DIR upfront.
        self.assertNotIn('rm -rf "$APP_DIR"\nmkdir -p', text)
        self.assertIn('STAGED_APP_DIR="$STAGE_DIR/$APP_BUNDLE_NAME"', text)
        self.assertIn('/bin/mv "$STAGED_APP_DIR" "$APP_DIR"', text)

        # Asserts packaged bundle contains WebUIBundle/index.html before signing/swapping.
        self.assertIn('resonant_find_webui_index_in_bundle "$RESOURCES_DIR/Resonant_Resonant.bundle"', text)
        self.assertLess(
            text.index('resonant_find_webui_index_in_bundle "$RESOURCES_DIR/Resonant_Resonant.bundle"'),
            text.index('codesign "${codesign_args[@]}" "$STAGED_APP_DIR"'),
        )
        self.assertLess(
            text.index('codesign "${codesign_args[@]}" "$STAGED_APP_DIR"'),
            text.index('/bin/mv "$STAGED_APP_DIR" "$APP_DIR"'),
        )

        # Reads Info.plist from the swapped $APP_DIR, not the moved staging path.
        self.assertIn('"$APP_DIR/Contents/Info.plist"', text)
        self.assertNotIn('Print :ResonantAppEnvironment\' "$CONTENTS_DIR/Info.plist"', text)

    def test_run_packaged_app_repackages_when_webui_bundle_missing_or_stale(self) -> None:
        text = self._read("scripts/run_packaged_app.sh")
        self.assertIn('resonant_find_webui_index_in_bundle "${BUILT_PRODUCTS_DIR}/Resonant_Resonant.bundle"', text)
        self.assertIn('resonant_find_webui_index_in_bundle "$app_dir/Contents/Resources/Resonant_Resonant.bundle"', text)
        self.assertIn('resonant_find_webui_index_in_bundle "$source_products_dir/Resonant_Resonant.bundle"', text)
        self.assertIn('"$source_webui_index" -nt "$packaged_webui_index"', text)
        self.assertIn('"$built_webui_index" -nt "$packaged_webui_index"', text)
        self.assertIn('needs_repackage "$APP_DIR" "$SOURCE_EXECUTABLE" "$SOURCE_PRODUCTS_DIR"', text)

    def test_vite_config_preserves_webui_outdir_across_builds(self) -> None:
        text = self._read("WebUI/vite.config.ts")
        self.assertRegex(text, re.compile(r"\bemptyOutDir\s*:\s*false\b"))


if __name__ == "__main__":
    unittest.main()
