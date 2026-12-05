import contextlib
import importlib.util
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "compare_perf", Path(__file__).resolve().parents[1] / "compare_perf.py"
)
compare_perf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compare_perf)


def _metric(samples: list[float], unit: str = "ms", direction: str = "lower_is_better") -> dict:
    sorted_vals = sorted(samples)
    mean = sum(sorted_vals) / len(sorted_vals)
    return {
        "unit": unit,
        "direction": direction,
        "raw_samples": samples,
        "summary": {
            "n": len(samples),
            "mean": mean,
            "p50": sorted_vals[len(sorted_vals) // 2],
            "p95": sorted_vals[int((len(sorted_vals) - 1) * 0.95)],
            "p99": sorted_vals[int((len(sorted_vals) - 1) * 0.99)],
            "max": sorted_vals[-1],
        },
    }


def _report(metrics: dict[str, dict], git_rev: str = "abc1234") -> dict:
    return {
        "schema_version": 1,
        "git_rev": git_rev,
        "build_config": "release",
        "host_arch": "arm64",
        "scenarios": {
            "sample_scenario": {
                "metrics": metrics,
                "counters": {},
                "parity": {"sha256": "deadbeef" * 8, "sample_outputs": ["ok"]},
            }
        },
    }


class ComparePerfTests(unittest.TestCase):
    def _run_compare(self, base_metrics: dict[str, dict], cand_metrics: dict[str, dict]) -> tuple[int, dict]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_path = tmp_path / "base.json"
            cand_path = tmp_path / "cand.json"
            diff_path = tmp_path / "diff.json"
            base_path.write_text(json.dumps(_report(base_metrics, "base111")), encoding="utf-8")
            cand_path.write_text(json.dumps(_report(cand_metrics, "cand222")), encoding="utf-8")

            stdout = io.StringIO()
            with (
                patch.object(
                    compare_perf.sys,
                    "argv",
                    ["compare_perf.py", str(base_path), str(cand_path), "--json-out", str(diff_path)],
                ),
                contextlib.redirect_stdout(stdout),
            ):
                code = compare_perf.main()

            return code, json.loads(diff_path.read_text(encoding="utf-8"))

    def test_single_and_two_sample_metrics_are_descriptive(self):
        code, diff = self._run_compare(
            {"single_ms": _metric([10.0]), "pair_ms": _metric([10.0, 12.0])},
            {"single_ms": _metric([2.0]), "pair_ms": _metric([20.0, 22.0])},
        )
        self.assertEqual(code, 0)
        verdicts = {row["metric"]: row["verdict"] for row in diff["metrics"]}
        self.assertEqual(verdicts["single_ms"], "DESCRIPTIVE")
        self.assertEqual(verdicts["pair_ms"], "DESCRIPTIVE")
        self.assertEqual(diff["regressions"], [])

    def test_sub_millisecond_delta_is_neutral_despite_large_relative_change(self):
        code, diff = self._run_compare(
            {"tiny_ms": _metric([0.50, 0.52, 0.48, 0.51])},
            {"tiny_ms": _metric([0.10, 0.11, 0.09, 0.10])},
        )
        self.assertEqual(code, 0)
        self.assertEqual(diff["metrics"][0]["verdict"], "NEUTRAL")

        code_up, diff_up = self._run_compare(
            {"tiny_ms": _metric([0.10, 0.11, 0.09, 0.10])},
            {"tiny_ms": _metric([0.50, 0.52, 0.48, 0.51])},
        )
        self.assertEqual(code_up, 0)
        self.assertEqual(diff_up["metrics"][0]["verdict"], "NEUTRAL")

    def test_three_or_more_samples_past_one_ms_flag_improved_and_regression(self):
        code_ok, diff_ok = self._run_compare(
            {"real_ms": _metric([20.0, 21.0, 19.5, 20.5])},
            {"real_ms": _metric([10.0, 10.5, 9.8, 10.2])},
        )
        self.assertEqual(code_ok, 0)
        self.assertEqual(diff_ok["metrics"][0]["verdict"], "IMPROVED")

        code_reg, diff_reg = self._run_compare(
            {"real_ms": _metric([10.0, 10.5, 9.8, 10.2])},
            {"real_ms": _metric([20.0, 21.0, 19.5, 20.5])},
        )
        self.assertEqual(code_reg, 1)
        self.assertEqual(diff_reg["metrics"][0]["verdict"], "REGRESSION")
        self.assertEqual(diff_reg["regressions"], ["sample_scenario.real_ms"])

    def _run_reports_split(
        self,
        base_report: dict,
        cand_report: dict,
        aa_noise: dict | None = None,
    ) -> tuple[int, str, str, dict | None]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_path = tmp_path / "base.json"
            cand_path = tmp_path / "cand.json"
            diff_path = tmp_path / "diff.json"
            base_path.write_text(json.dumps(base_report), encoding="utf-8")
            cand_path.write_text(json.dumps(cand_report), encoding="utf-8")

            argv = ["compare_perf.py", str(base_path), str(cand_path), "--json-out", str(diff_path)]
            if aa_noise is not None:
                aa_path = tmp_path / "aa.json"
                aa_path.write_text(json.dumps(aa_noise), encoding="utf-8")
                argv.extend(["--aa-noise", str(aa_path)])

            stdout = io.StringIO()
            stderr = io.StringIO()
            with (
                patch.object(compare_perf.sys, "argv", argv),
                contextlib.redirect_stdout(stdout),
                contextlib.redirect_stderr(stderr),
            ):
                code = compare_perf.main()

            payload = json.loads(diff_path.read_text(encoding="utf-8")) if diff_path.exists() else None
            return code, stdout.getvalue(), stderr.getvalue(), payload

    def _run_reports(
        self,
        base_report: dict,
        cand_report: dict,
        aa_noise: dict | None = None,
    ) -> tuple[int, str, dict | None]:
        code, stdout, stderr, payload = self._run_reports_split(base_report, cand_report, aa_noise=aa_noise)
        return code, stdout + stderr, payload

    def test_dropped_scenario_and_non_raw_input_fail_parity_gate(self):
        base = _report({"real_ms": _metric([10.0, 10.5, 9.8])}, "base111")
        base["scenarios"]["dropped_scenario"] = {
            "metrics": {"m": _metric([5.0, 5.1, 4.9])},
            "counters": {},
            "parity": {"sha256": "cafebabe" * 8, "sample_outputs": ["x"]},
        }
        cand_missing = _report({"real_ms": _metric([10.0, 10.5, 9.8])}, "cand222")
        code, output, diff = self._run_reports(base, cand_missing)
        self.assertEqual(code, 1)
        self.assertEqual(diff["parity_failures"], ["dropped_scenario"])
        self.assertIn("MISSING", output)

        # Missing SHA256 inside an existing scenario must also fail parity.
        cand_no_sha = _report({"real_ms": _metric([10.0, 10.5, 9.8])}, "cand222")
        cand_no_sha["scenarios"]["sample_scenario"]["parity"] = {}
        cand_no_sha["scenarios"]["dropped_scenario"] = {
            "metrics": {"m": _metric([5.0, 5.1, 4.9])},
            "counters": {},
            "parity": {"sha256": "cafebabe" * 8, "sample_outputs": ["x"]},
        }
        code_sha, output_sha, diff_sha = self._run_reports(base, cand_no_sha)
        self.assertEqual(code_sha, 1)
        self.assertEqual(diff_sha["parity_failures"], ["sample_scenario"])
        self.assertIn("MISSING_SHA256", output_sha)

        # Passing a comparison summary JSON in place of a raw report must return exit 2.
        summary_like = {"schema_version": 1, "baseline_rev": "a", "candidate_rev": "b", "metrics": []}
        code_bad, err_bad, diff_bad = self._run_reports(base, summary_like)
        self.assertEqual(code_bad, 2)
        self.assertIsNone(diff_bad)
        self.assertIn("ERROR:", err_bad)

    def test_zero_baseline_ratio_reports_improved_and_na_relative_pct(self):
        code, output, diff = self._run_reports(
            _report({"reuse_rate": _metric([0.0, 0.0, 0.0, 0.0, 0.0], unit="ratio", direction="higher_is_better")}),
            _report({"reuse_rate": _metric([1.0, 1.0, 1.0, 1.0, 1.0], unit="ratio", direction="higher_is_better")}),
        )
        self.assertEqual(code, 0)
        row = diff["metrics"][0]
        self.assertEqual(row["verdict"], "IMPROVED")
        self.assertIsNone(row["rel_delta_pct"])
        self.assertIn("+1.000 (n/a)", output)

    def test_aa_noise_filters_both_improvements_and_regressions(self):
        aa_noise = {
            "schema_version": 1,
            "metrics": [
                {"scenario": "sample_scenario", "metric": "lat_ms", "rel_delta_pct": 30.0},
                {"scenario": "sample_scenario", "metric": "reuse_ratio", "rel_delta_pct": 30.0},
            ],
        }
        # 20% regression & 20% improvement are within 30% A/A floor -> both NEUTRAL.
        code_reg, _, diff_reg = self._run_reports(
            _report({
                "lat_ms": _metric([10.0, 10.0, 10.0]),
                "reuse_ratio": _metric([1.0, 1.0, 1.0], unit="ratio", direction="higher_is_better"),
            }),
            _report({
                "lat_ms": _metric([12.0, 12.0, 12.0]),
                "reuse_ratio": _metric([0.8, 0.8, 0.8], unit="ratio", direction="higher_is_better"),
            }),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_reg, 0)
        self.assertEqual(diff_reg["regressions"], [])
        self.assertEqual([r["verdict"] for r in diff_reg["metrics"]], ["NEUTRAL", "NEUTRAL"])

        code_imp, _, diff_imp = self._run_reports(
            _report({
                "lat_ms": _metric([10.0, 10.0, 10.0]),
                "reuse_ratio": _metric([0.5, 0.5, 0.5], unit="ratio", direction="higher_is_better"),
            }),
            _report({
                "lat_ms": _metric([8.0, 8.0, 8.0]),
                "reuse_ratio": _metric([0.6, 0.6, 0.6], unit="ratio", direction="higher_is_better"),
            }),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_imp, 0)
        self.assertEqual([r["verdict"] for r in diff_imp["metrics"]], ["NEUTRAL", "NEUTRAL"])

        # 50% regression past 30% A/A floor still fails.
        code_real, _, diff_real = self._run_reports(
            _report({"lat_ms": _metric([10.0, 10.0, 10.0])}),
            _report({"lat_ms": _metric([15.0, 15.0, 15.0])}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_real, 1)
        self.assertEqual(diff_real["metrics"][0]["verdict"], "REGRESSION")

    def test_bootstrap_uses_independent_resampling_for_equal_sample_counts(self):
        lo, hi = compare_perf.bootstrap_mean_delta_ci([10.0, 20.0, 30.0], [12.0, 22.0, 32.0])
        self.assertLess(lo, 2.0)
        self.assertGreater(hi, 2.0)

    def test_missing_baseline_metric_fails_comparison_gate(self):
        code, diff = self._run_compare(
            {
                "present_ms": _metric([10.0, 10.5, 9.8, 10.2]),
                "dropped_ms": _metric([15.0, 15.2, 14.9, 15.1]),
            },
            {"present_ms": _metric([10.1, 10.4, 9.9, 10.3])},
        )
        self.assertEqual(code, 1)
        self.assertEqual(diff["missing_metrics"], ["sample_scenario.dropped_ms"])
        verdicts = {row["metric"]: row["verdict"] for row in diff["metrics"]}
        self.assertEqual(verdicts["dropped_ms"], "MISSING")

    def test_metric_unit_or_direction_mismatch_returns_input_error(self):
        code_dir, output_dir, diff_dir = self._run_reports(
            _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="higher_is_better")}),
        )
        self.assertEqual(code_dir, 2)
        self.assertIsNone(diff_dir)
        self.assertIn("direction mismatch", output_dir)

        code_unit, output_unit, diff_unit = self._run_reports(
            _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ratio", direction="lower_is_better")}),
        )
        self.assertEqual(code_unit, 2)
        self.assertIsNone(diff_unit)
        self.assertIn("unit mismatch", output_unit)

    def test_zero_baseline_applies_absolute_aa_noise_floor(self):
        aa_code, _, aa_noise = self._run_reports(
            _report({
                "lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better"),
                "reuse_ratio": _metric([0.0, 0.0, 0.0], unit="ratio", direction="higher_is_better"),
            }),
            _report({
                "lat_ms": _metric([2.9, 3.0, 3.1], unit="ms", direction="lower_is_better"),
                "reuse_ratio": _metric([0.29, 0.30, 0.31], unit="ratio", direction="higher_is_better"),
            }),
        )
        self.assertEqual(aa_code, 1)

        code_within, _, diff_within = self._run_reports(
            _report({
                "lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better"),
                "reuse_ratio": _metric([0.0, 0.0, 0.0], unit="ratio", direction="higher_is_better"),
            }),
            _report({
                "lat_ms": _metric([1.9, 2.0, 2.1], unit="ms", direction="lower_is_better"),
                "reuse_ratio": _metric([0.19, 0.20, 0.21], unit="ratio", direction="higher_is_better"),
            }),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_within, 0)
        self.assertEqual(diff_within["regressions"], [])
        self.assertEqual([r["verdict"] for r in diff_within["metrics"]], ["NEUTRAL", "NEUTRAL"])

        code_reg, _, diff_reg = self._run_reports(
            _report({"lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([3.9, 4.0, 4.1], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_reg, 1)
        self.assertEqual(diff_reg["metrics"][0]["verdict"], "REGRESSION")
        self.assertEqual(diff_reg["regressions"], ["sample_scenario.lat_ms"])

        code_imp, _, diff_imp = self._run_reports(
            _report({"reuse_ratio": _metric([0.0, 0.0, 0.0], unit="ratio", direction="higher_is_better")}),
            _report({"reuse_ratio": _metric([0.49, 0.50, 0.51], unit="ratio", direction="higher_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_imp, 0)
        self.assertEqual(diff_imp["metrics"][0]["verdict"], "IMPROVED")

    def test_aa_noise_unit_mismatch_returns_input_error(self):
        aa_code, _, aa_us = self._run_reports(
            _report({"lat_ms": _metric([0.0, 0.0, 0.0], unit="us", direction="lower_is_better")}),
            _report({"lat_ms": _metric([1990.0, 2000.0, 2010.0], unit="us", direction="lower_is_better")}),
        )
        self.assertEqual(aa_code, 1)

        code_us, out_us, diff_us = self._run_reports(
            _report({"lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([19.9, 20.0, 20.1], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_us,
        )
        self.assertEqual(code_us, 2)
        self.assertIsNone(diff_us)
        self.assertIn("A/A noise unit mismatch", out_us)

        aa_unitless_abs = {
            "schema_version": 1,
            "metrics": [
                {"scenario": "sample_scenario", "metric": "lat_ms", "abs_delta": 2000.0},
            ],
        }
        code_missing, out_missing, diff_missing = self._run_reports(
            _report({"lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([19.9, 20.0, 20.1], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_unitless_abs,
        )
        self.assertEqual(code_missing, 2)
        self.assertIsNone(diff_missing)
        self.assertIn("A/A noise unit mismatch", out_missing)

    def test_duplicate_aa_noise_metric_row_returns_input_error(self):
        aa_dup = {
            "schema_version": 1,
            "metrics": [
                {"scenario": "sample_scenario", "metric": "lat_ms", "unit": "us", "abs_delta": 2000.0},
                {"scenario": "sample_scenario", "metric": "lat_ms", "unit": "ms", "rel_delta_pct": 0.0},
            ],
        }
        code, output, diff = self._run_reports(
            _report({"lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([19.9, 20.0, 20.1], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_dup,
        )
        self.assertEqual(code, 2)
        self.assertIsNone(diff)
        self.assertIn("duplicate A/A noise row", output)

    def test_malformed_aa_noise_inputs_return_input_error(self):
        base = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        cand = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})

        malformed_payloads = [
            _report({"lat_ms": _metric([10.0, 10.0, 10.0])}),
            {"metrics": []},
            {"schema_version": 1, "metrics": [{"scenario": 123, "metric": "lat_ms", "rel_delta_pct": 10.0}]},
            {"schema_version": 1, "metrics": [{"scenario": "sample_scenario", "metric": True, "rel_delta_pct": 10.0}]},
            {
                "schema_version": 1,
                "metrics": [{"scenario": "sample_scenario", "metric": "lat_ms", "unit": None, "rel_delta_pct": 10.0}],
            },
            {
                "schema_version": 1,
                "metrics": [{"scenario": "sample_scenario", "metric": "lat_ms", "direction": None, "rel_delta_pct": 10.0}],
            },
            {
                "schema_version": 1,
                "metrics": [{"scenario": "sample_scenario", "metric": "lat_ms", "unit": "ms", "abs_delta": True}],
            },
            {
                "schema_version": 1,
                "metrics": [{"scenario": "sample_scenario", "metric": "lat_ms", "unit": "ms", "abs_delta": 10**400}],
            },
            {
                "schema_version": 1,
                "metrics": [{"scenario": "sample_scenario", "metric": "lat_ms", "rel_delta_pct": 10**400}],
            },
        ]
        for payload in malformed_payloads:
            code, stdout, stderr, diff = self._run_reports_split(base, cand, aa_noise=payload)
            self.assertEqual(code, 2, msg=f"payload={payload!r} stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_aa_noise_tuple_keys_do_not_collide_on_delimiter(self):
        base = {
            "schema_version": 1,
            "git_rev": "base111",
            "build_config": "release",
            "host_arch": "arm64",
            "scenarios": {
                "a": {
                    "metrics": {"b::c": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")},
                    "counters": {},
                    "parity": {"sha256": "deadbeef" * 8, "sample_outputs": ["ok"]},
                }
            },
        }
        cand = {
            "schema_version": 1,
            "git_rev": "cand222",
            "build_config": "release",
            "host_arch": "arm64",
            "scenarios": {
                "a": {
                    "metrics": {"b::c": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")},
                    "counters": {},
                    "parity": {"sha256": "deadbeef" * 8, "sample_outputs": ["ok"]},
                }
            },
        }
        aa_other_metric = {
            "schema_version": 1,
            "metrics": [
                {
                    "scenario": "a::b",
                    "metric": "c",
                    "unit": "ms",
                    "direction": "lower_is_better",
                    "rel_delta_pct": 150.0,
                }
            ],
        }
        code, output, diff = self._run_reports(base, cand, aa_noise=aa_other_metric)
        self.assertEqual(code, 1, msg=output)
        self.assertEqual(diff["metrics"][0]["verdict"], "REGRESSION")
        self.assertEqual(diff["regressions"], ["a.b::c"])

    def test_missing_or_invalid_metric_summary_returns_input_error(self):
        base = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})

        cand_no_summary = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        del cand_no_summary["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"]

        cand_missing_mean = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_missing_mean["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"] = {"p95": 20.0}

        base_missing_p95 = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        base_missing_p95["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"] = {"mean": 10.0}

        base_sz = _report({"drops": _metric([1.0, 1.0, 1.0], unit="count", direction="structural_zero")})
        cand_sz_missing_max = _report({"drops": _metric([0.0, 0.0, 0.0], unit="count", direction="structural_zero")})
        del cand_sz_missing_max["scenarios"]["sample_scenario"]["metrics"]["drops"]["summary"]["max"]

        cand_overflow_sample = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_overflow_sample["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["raw_samples"] = [20.0, 10**400, 20.0]

        cases = [
            (base, cand_no_summary),
            (base, cand_missing_mean),
            (base_missing_p95, _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})),
            (base_sz, cand_sz_missing_max),
            (base, cand_overflow_sample),
        ]
        for b_rep, c_rep in cases:
            code, stdout, stderr, diff = self._run_reports_split(b_rep, c_rep)
            self.assertEqual(code, 2, msg=f"stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_missing_raw_samples_and_malformed_non_shared_scenarios_return_input_error(self):
        valid_base = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        valid_cand = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})

        cand_missing_samples = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        del cand_missing_samples["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["raw_samples"]

        base_with_null_old_scenario = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        base_with_null_old_scenario["scenarios"]["old"] = None

        cand_with_bad_only_scenario = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_with_bad_only_scenario["scenarios"]["cand_only"] = {
            "metrics": {"broken": {"unit": "ms", "direction": "lower_is_better"}},
            "counters": {},
            "parity": {"sha256": "deadbeef" * 8, "sample_outputs": ["ok"]},
        }

        bad_parity_type = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        bad_parity_type["scenarios"]["old"] = {"metrics": {}, "counters": {}, "parity": "not-a-dict"}

        bad_parity_outputs = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        bad_parity_outputs["scenarios"]["old"] = {
            "metrics": {},
            "counters": {},
            "parity": {"sha256": "deadbeef" * 8, "sample_outputs": [123]},
        }

        bad_counters = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        bad_counters["scenarios"]["old"] = {
            "metrics": {},
            "counters": {"c": "bad"},
            "parity": {"sha256": "deadbeef" * 8, "sample_outputs": ["ok"]},
        }

        cases = [
            (valid_base, cand_missing_samples),
            (base_with_null_old_scenario, valid_cand),
            (valid_base, cand_with_bad_only_scenario),
            (bad_parity_type, valid_cand),
            (bad_parity_outputs, valid_cand),
            (bad_counters, valid_cand),
        ]
        for b_rep, c_rep in cases:
            code, stdout, stderr, diff = self._run_reports_split(b_rep, c_rep)
            self.assertEqual(code, 2, msg=f"stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_empty_raw_samples_and_invalid_schema_or_aa_direction_return_input_error(self):
        valid_sz_base = _report({"invalidations": _metric([4.0], unit="count", direction="structural_zero")})
        cand_empty_sz = _report(
            {
                "invalidations": {
                    "unit": "count",
                    "direction": "structural_zero",
                    "raw_samples": [],
                    "summary": {"n": 0, "mean": 0.0, "p50": 0.0, "p95": 0.0, "p99": 0.0, "max": 0.0},
                }
            }
        )

        valid_lib = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        empty_lib = _report(
            {
                "lat_ms": {
                    "unit": "ms",
                    "direction": "lower_is_better",
                    "raw_samples": [],
                    "summary": {"n": 0, "mean": 0.0, "p50": 0.0, "p95": 0.0, "p99": 0.0, "max": 0.0},
                }
            }
        )

        no_schema_base = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        no_schema_cand = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        del no_schema_base["schema_version"]
        del no_schema_cand["schema_version"]

        bad_aa_dir = {
            "schema_version": 1,
            "metrics": [
                {"scenario": "sample_scenario", "metric": "lat_ms", "direction": "sideways", "rel_delta_pct": 10.0}
            ],
        }

        cases = [
            (valid_sz_base, cand_empty_sz, None),
            (valid_lib, empty_lib, None),
            (empty_lib, valid_lib, None),
            (no_schema_base, no_schema_cand, None),
            (valid_lib, valid_lib, bad_aa_dir),
        ]
        for b_rep, c_rep, aa in cases:
            code, stdout, stderr, diff = self._run_reports_split(b_rep, c_rep, aa_noise=aa)
            self.assertEqual(code, 2, msg=f"stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_summary_inconsistent_with_raw_samples_returns_input_error(self):
        base_sz = _report({"invalidations": _metric([4.0], unit="count", direction="structural_zero")})
        cand_spoofed_sz_max = _report({"invalidations": _metric([9.0], unit="count", direction="structural_zero")})
        cand_spoofed_sz_max["scenarios"]["sample_scenario"]["metrics"]["invalidations"]["summary"]["max"] = 0.0

        base_spoofed_sz_max = _report({"invalidations": _metric([4.0], unit="count", direction="structural_zero")})
        base_spoofed_sz_max["scenarios"]["sample_scenario"]["metrics"]["invalidations"]["summary"]["max"] = 99.0
        cand_zero_sz = _report({"invalidations": _metric([0.0], unit="count", direction="structural_zero")})

        valid_lib = _report({"lat_ms": _metric([10.0, 10.0, 10.0], unit="ms", direction="lower_is_better")})
        cand_spoofed_mean = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_spoofed_mean["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"]["mean"] = 0.0

        cand_spoofed_p95 = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_spoofed_p95["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"]["p95"] = 0.0

        cand_mismatched_n = _report({"lat_ms": _metric([20.0, 20.0, 20.0], unit="ms", direction="lower_is_better")})
        cand_mismatched_n["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"]["n"] = 0

        cand_negative_sz = _report({"invalidations": _metric([-1.0], unit="count", direction="structural_zero")})

        cases = [
            (base_sz, cand_spoofed_sz_max),
            (base_spoofed_sz_max, cand_zero_sz),
            (valid_lib, cand_spoofed_mean),
            (valid_lib, cand_spoofed_p95),
            (valid_lib, cand_mismatched_n),
            (base_sz, cand_negative_sz),
        ]
        for b_rep, c_rep in cases:
            code, stdout, stderr, diff = self._run_reports_split(b_rep, c_rep)
            self.assertEqual(code, 2, msg=f"stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_exact_max_and_relative_pct_overflow_return_input_error(self):
        base_large_sz = _report(
            {"invalidations": _metric([1000000000.0], unit="count", direction="structural_zero")}
        )
        cand_spoofed_large_sz = _report(
            {"invalidations": _metric([1000000001.0], unit="count", direction="structural_zero")}
        )
        cand_spoofed_large_sz["scenarios"]["sample_scenario"]["metrics"]["invalidations"]["summary"]["max"] = (
            1000000000.0
        )

        base_single_lib = _report({"lat_ms": _metric([1000000000.0], unit="ms", direction="lower_is_better")})
        cand_spoofed_single_mean = _report(
            {"lat_ms": _metric([1000000001.0], unit="ms", direction="lower_is_better")}
        )
        cand_spoofed_single_mean["scenarios"]["sample_scenario"]["metrics"]["lat_ms"]["summary"]["mean"] = 1000000000.0

        base_one = _report({"lat_ms": _metric([1.0], unit="ms", direction="lower_is_better")})
        cand_huge = _report({"lat_ms": _metric([1e307], unit="ms", direction="lower_is_better")})

        base_tiny = _report({"lat_ms": _metric([1e-11], unit="ms", direction="lower_is_better")})
        cand_big = _report({"lat_ms": _metric([1e300], unit="ms", direction="lower_is_better")})

        cases = [
            (base_large_sz, cand_spoofed_large_sz),
            (base_single_lib, cand_spoofed_single_mean),
            (base_one, cand_huge),
            (base_tiny, cand_big),
        ]
        for b_rep, c_rep in cases:
            code, stdout, stderr, diff = self._run_reports_split(b_rep, c_rep)
            self.assertEqual(code, 2, msg=f"stderr={stderr!r}")
            self.assertEqual(stdout, "")
            self.assertIn("ERROR:", stderr)
            self.assertIsNone(diff)

    def test_negative_baseline_preserves_verdict_direction_and_rel_pct_sign(self):
        code_hib_reg, _, diff_hib_reg = self._run_reports(
            _report({"score": _metric([-10.0, -10.0, -10.0], unit="pts", direction="higher_is_better")}),
            _report({"score": _metric([-20.0, -20.0, -20.0], unit="pts", direction="higher_is_better")}),
        )
        self.assertEqual(code_hib_reg, 1)
        self.assertEqual(diff_hib_reg["regressions"], ["sample_scenario.score"])
        self.assertEqual(diff_hib_reg["metrics"][0]["verdict"], "REGRESSION")
        self.assertEqual(diff_hib_reg["metrics"][0]["rel_delta_pct"], -100.0)

        code_hib_imp, _, diff_hib_imp = self._run_reports(
            _report({"score": _metric([-20.0, -20.0, -20.0], unit="pts", direction="higher_is_better")}),
            _report({"score": _metric([-10.0, -10.0, -10.0], unit="pts", direction="higher_is_better")}),
        )
        self.assertEqual(code_hib_imp, 0)
        self.assertEqual(diff_hib_imp["regressions"], [])
        self.assertEqual(diff_hib_imp["metrics"][0]["verdict"], "IMPROVED")
        self.assertEqual(diff_hib_imp["metrics"][0]["rel_delta_pct"], 50.0)

        code_lib_reg, _, diff_lib_reg = self._run_reports(
            _report({"lat_ms": _metric([-20.0, -20.0, -20.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([-10.0, -10.0, -10.0], unit="ms", direction="lower_is_better")}),
        )
        self.assertEqual(code_lib_reg, 1)
        self.assertEqual(diff_lib_reg["regressions"], ["sample_scenario.lat_ms"])
        self.assertEqual(diff_lib_reg["metrics"][0]["verdict"], "REGRESSION")
        self.assertEqual(diff_lib_reg["metrics"][0]["rel_delta_pct"], 50.0)

        code_lib_imp, _, diff_lib_imp = self._run_reports(
            _report({"lat_ms": _metric([-10.0, -10.0, -10.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([-20.0, -20.0, -20.0], unit="ms", direction="lower_is_better")}),
        )
        self.assertEqual(code_lib_imp, 0)
        self.assertEqual(diff_lib_imp["regressions"], [])
        self.assertEqual(diff_lib_imp["metrics"][0]["verdict"], "IMPROVED")
        self.assertEqual(diff_lib_imp["metrics"][0]["rel_delta_pct"], -100.0)

    def test_zero_baseline_aa_noise_applies_absolute_floor_to_nonzero_comparison(self):
        aa_code, _, aa_noise = self._run_reports(
            _report(
                {
                    "lat_ms": _metric([0.0, 0.0, 0.0], unit="ms", direction="lower_is_better"),
                    "reuse_ratio": _metric([0.0, 0.0, 0.0], unit="ratio", direction="higher_is_better"),
                }
            ),
            _report(
                {
                    "lat_ms": _metric([3.0, 3.0, 3.0], unit="ms", direction="lower_is_better"),
                    "reuse_ratio": _metric([0.3, 0.3, 0.3], unit="ratio", direction="higher_is_better"),
                }
            ),
        )
        self.assertEqual(aa_code, 1)

        code_within_reg, _, diff_within_reg = self._run_reports(
            _report({"lat_ms": _metric([1.0, 1.0, 1.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([3.0, 3.0, 3.0], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_within_reg, 0)
        self.assertEqual(diff_within_reg["regressions"], [])
        self.assertEqual(diff_within_reg["metrics"][0]["verdict"], "NEUTRAL")

        code_past_reg, _, diff_past_reg = self._run_reports(
            _report({"lat_ms": _metric([1.0, 1.0, 1.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([5.0, 5.0, 5.0], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_past_reg, 1)
        self.assertEqual(diff_past_reg["regressions"], ["sample_scenario.lat_ms"])
        self.assertEqual(diff_past_reg["metrics"][0]["verdict"], "REGRESSION")

        code_within_imp, _, diff_within_imp = self._run_reports(
            _report({"lat_ms": _metric([3.0, 3.0, 3.0], unit="ms", direction="lower_is_better")}),
            _report({"lat_ms": _metric([1.0, 1.0, 1.0], unit="ms", direction="lower_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_within_imp, 0)
        self.assertEqual(diff_within_imp["metrics"][0]["verdict"], "NEUTRAL")

        code_hib_within, _, diff_hib_within = self._run_reports(
            _report({"reuse_ratio": _metric([0.1, 0.1, 0.1], unit="ratio", direction="higher_is_better")}),
            _report({"reuse_ratio": _metric([0.3, 0.3, 0.3], unit="ratio", direction="higher_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_hib_within, 0)
        self.assertEqual(diff_hib_within["metrics"][0]["verdict"], "NEUTRAL")

        code_hib_past, _, diff_hib_past = self._run_reports(
            _report({"reuse_ratio": _metric([0.1, 0.1, 0.1], unit="ratio", direction="higher_is_better")}),
            _report({"reuse_ratio": _metric([0.5, 0.5, 0.5], unit="ratio", direction="higher_is_better")}),
            aa_noise=aa_noise,
        )
        self.assertEqual(code_hib_past, 0)
        self.assertEqual(diff_hib_past["metrics"][0]["verdict"], "IMPROVED")

    def test_aa_noise_floor_tolerates_floating_point_rounding_at_equality(self):
        aa_code, _, aa_abs_noise = self._run_reports(
            _report({"err_ratio": _metric([0.0, 0.0, 0.0], unit="ratio", direction="lower_is_better")}),
            _report({"err_ratio": _metric([0.3, 0.3, 0.3], unit="ratio", direction="lower_is_better")}),
        )
        self.assertEqual(aa_code, 1)

        code_eq, _, diff_eq = self._run_reports(
            _report({"err_ratio": _metric([0.1, 0.1, 0.1], unit="ratio", direction="lower_is_better")}),
            _report({"err_ratio": _metric([0.4, 0.4, 0.4], unit="ratio", direction="lower_is_better")}),
            aa_noise=aa_abs_noise,
        )
        self.assertEqual(code_eq, 0)
        self.assertEqual(diff_eq["regressions"], [])
        self.assertEqual(diff_eq["metrics"][0]["verdict"], "NEUTRAL")

        code_past, _, diff_past = self._run_reports(
            _report({"err_ratio": _metric([0.1, 0.1, 0.1], unit="ratio", direction="lower_is_better")}),
            _report({"err_ratio": _metric([0.41, 0.41, 0.41], unit="ratio", direction="lower_is_better")}),
            aa_noise=aa_abs_noise,
        )
        self.assertEqual(code_past, 1)
        self.assertEqual(diff_past["regressions"], ["sample_scenario.err_ratio"])
        self.assertEqual(diff_past["metrics"][0]["verdict"], "REGRESSION")

        aa_rel_noise = {
            "schema_version": 1,
            "metrics": [
                {
                    "scenario": "sample_scenario",
                    "metric": "err_ratio",
                    "unit": "ratio",
                    "direction": "lower_is_better",
                    "rel_delta_pct": 30.0,
                }
            ],
        }
        code_rel_eq, _, diff_rel_eq = self._run_reports(
            _report({"err_ratio": _metric([1.0, 1.0, 1.0], unit="ratio", direction="lower_is_better")}),
            _report({"err_ratio": _metric([1.3, 1.3, 1.3], unit="ratio", direction="lower_is_better")}),
            aa_noise=aa_rel_noise,
        )
        self.assertEqual(code_rel_eq, 0)
        self.assertEqual(diff_rel_eq["regressions"], [])
        self.assertEqual(diff_rel_eq["metrics"][0]["verdict"], "NEUTRAL")

        code_thresh, _, diff_thresh = self._run_reports(
            _report({"err_ratio": _metric([1.1, 1.1, 1.1], unit="ratio", direction="lower_is_better")}),
            _report({"err_ratio": _metric([1.21, 1.21, 1.21], unit="ratio", direction="lower_is_better")}),
        )
        self.assertEqual(code_thresh, 1)
        self.assertEqual(diff_thresh["regressions"], ["sample_scenario.err_ratio"])
        self.assertEqual(diff_thresh["metrics"][0]["verdict"], "REGRESSION")


if __name__ == "__main__":
    unittest.main()
