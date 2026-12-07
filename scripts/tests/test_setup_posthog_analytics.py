import json
import re
import sys
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import setup_posthog_analytics as spa  # noqa: E402

FORBIDDEN_CONTENT_FIELDS = (
    "transcript",
    "raw_transcript",
    "dictated_text",
    "dictation_text",
    "meeting_title",
    "meeting_notes",
    "meeting_summary",
    "meeting_transcript",
    "memo_text",
    "memo_title",
    "memo_body",
    "user_notes",
    "enhanced_notes",
    "post_meeting_notes",
    "window_title",
    "error_message",
    "surrounding_text",
    "selected_text",
    "clipboard_text",
    "vault_content",
)


class SetupPostHogAnalyticsTests(unittest.TestCase):
    def test_app_queries_are_scoped_to_resonant_swift_or_windows_only(self) -> None:
        for spec in spa.app_fixed_insights():
            sql = spec["query"]["source"]["query"]
            self.assertIn("resonant_swift", sql, spec["name"])
            self.assertNotIn("electron", sql.lower(), spec["name"])

        for spec in spa.app_product_health_insights():
            sql = spec["query"]["source"]["query"]
            self.assertIn("resonant_swift", sql, spec["name"])
            self.assertIn("resonant_windows", sql, spec["name"])
            self.assertNotIn("electron", sql.lower(), spec["name"])

    def test_app_queries_exclude_development_app_environment(self) -> None:
        for spec in spa.app_fixed_insights() + spa.app_product_health_insights():
            sql = spec["query"]["source"]["query"]
            self.assertIn("properties.app_environment", sql, spec["name"])
            self.assertIn("!= 'development'", sql, spec["name"])

    def test_no_insight_references_forbidden_content_properties(self) -> None:
        all_specs = (
            spa.app_fixed_insights()
            + spa.app_product_health_insights()
            + spa.site_insights()
        )
        for spec in all_specs:
            serialized = json.dumps(spec["query"]).lower()
            for field in FORBIDDEN_CONTENT_FIELDS:
                pattern = rf"\b{re.escape(field)}\b"
                self.assertIsNone(
                    re.search(pattern, serialized),
                    f"Insight {spec['name']!r} unexpectedly references forbidden field {field!r}",
                )

    def test_app_project_settings_keep_privacy_capture_disabled(self) -> None:
        payload = spa.app_project_settings_payload()
        self.assertFalse(payload["autocapture_web_vitals_opt_in"])
        self.assertFalse(payload["session_recording_opt_in"])
        self.assertFalse(payload["heatmaps_opt_in"])
        self.assertFalse(payload["capture_console_log_opt_in"])
        self.assertTrue(payload["session_recording_masking_config"]["maskAllInputs"])

    def test_insight_names_are_unique_and_serializable(self) -> None:
        all_specs = (
            spa.app_fixed_insights()
            + spa.app_product_health_insights()
            + spa.site_insights()
        )
        names = [spec["name"] for spec in all_specs]
        self.assertEqual(len(names), len(set(names)))
        encoded = json.dumps(all_specs)
        self.assertTrue(len(encoded) > 0)


if __name__ == "__main__":
    unittest.main()
