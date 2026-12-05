#!/usr/bin/env python3
"""Compare two PerformanceBaselineTests JSON reports with unpaired two-sample bootstrap CI and parity checks.

Usage:
  python3 scripts/compare_perf.py baseline.json candidate.json \
    [--aa-noise aa.json] [--allow-parity-change s1,s2] [--json-out diff.json]
"""

from __future__ import annotations

import argparse
import difflib
import json
import math
import random
import statistics
import sys
from pathlib import Path


def percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    if len(sorted_vals) == 1:
        return float(sorted_vals[0])
    rank = (len(sorted_vals) - 1) * pct
    lo = int(rank)
    hi = min(lo + 1, len(sorted_vals) - 1)
    w = rank - lo
    return sorted_vals[lo] * (1.0 - w) + sorted_vals[hi] * w


def bootstrap_mean_delta_ci(
    base: list[float], cand: list[float], iterations: int = 2000, seed: int = 42
) -> tuple[float, float]:
    """Return a 95% CI for mean(cand) - mean(base) via unpaired two-sample bootstrap.

    Baseline and candidate reports come from separate independent runs, so samples are
    resampled independently even when `len(base) == len(cand)`.
    """
    rng = random.Random(seed)
    n_b, n_c = len(base), len(cand)
    if n_b == 0 or n_c == 0:
        return (0.0, 0.0)
    deltas: list[float] = []
    for _ in range(iterations):
        b_mean = statistics.mean(base[rng.randrange(n_b)] for _ in range(n_b))
        c_mean = statistics.mean(cand[rng.randrange(n_c)] for _ in range(n_c))
        deltas.append(c_mean - b_mean)
    deltas.sort()
    return (percentile(deltas, 0.025), percentile(deltas, 0.975))


def _parse_required_finite_number(value: object) -> tuple[bool, float]:
    if value is None or isinstance(value, bool) or not isinstance(value, (int, float)):
        return (False, 0.0)
    try:
        num = float(value)
    except OverflowError:
        return (False, 0.0)
    if not math.isfinite(num):
        return (False, 0.0)
    return (True, num)


def _parse_optional_finite_number(value: object) -> tuple[bool, float | None]:
    if value is None:
        return (True, None)
    ok, num = _parse_required_finite_number(value)
    return (ok, abs(num) if ok else None)


def _exceeds_floor(value: float, floor: float) -> bool:
    return value > floor and not math.isclose(value, floor, rel_tol=1e-9, abs_tol=1e-12)


def _meets_threshold(value: float, threshold: float) -> bool:
    return value >= threshold or math.isclose(value, threshold, rel_tol=1e-9, abs_tol=1e-12)


VALID_DIRECTIONS = {"lower_is_better", "higher_is_better", "structural_zero"}


def _validate_metric_record(label: str, scenario: str, metric: str, rec: object) -> str | None:
    if not isinstance(rec, dict):
        return f"ERROR: invalid {label} metric record for {scenario}.{metric} (expected object)"
    if "unit" in rec and not isinstance(rec["unit"], str):
        return f"ERROR: invalid {label} unit for {scenario}.{metric}: {rec['unit']!r}"
    if "direction" in rec and (
        not isinstance(rec["direction"], str)
        or rec["direction"] not in VALID_DIRECTIONS
    ):
        return f"ERROR: invalid {label} direction for {scenario}.{metric}: {rec['direction']!r}"
    if "raw_samples" not in rec or not isinstance(rec["raw_samples"], list) or not rec["raw_samples"]:
        return f"ERROR: missing or empty {label} raw_samples for {scenario}.{metric} (expected non-empty list)"
    parsed_samples: list[float] = []
    for sample in rec["raw_samples"]:
        ok, num = _parse_required_finite_number(sample)
        if not ok:
            return f"ERROR: invalid {label} sample value for {scenario}.{metric}: {sample!r}"
        parsed_samples.append(num)
    sorted_samples = sorted(parsed_samples)
    n = len(sorted_samples)
    direction = rec.get("direction", "lower_is_better")
    if direction == "structural_zero" and sorted_samples[0] < 0:
        return f"ERROR: negative {label} structural_zero sample for {scenario}.{metric}: {sorted_samples[0]!r}"
    try:
        expected_mean = math.fsum(parsed_samples) / n
    except OverflowError:
        return f"ERROR: {label} sample mean overflow for {scenario}.{metric}"
    if not math.isfinite(expected_mean):
        return f"ERROR: non-finite {label} sample mean for {scenario}.{metric}"
    summary = rec.get("summary")
    if not isinstance(summary, dict):
        return f"ERROR: missing or invalid {label} summary for {scenario}.{metric}"
    if "n" in summary:
        summary_n = summary["n"]
        if isinstance(summary_n, bool) or not isinstance(summary_n, int) or summary_n != n:
            return f"ERROR: {label} summary.n mismatch for {scenario}.{metric}: {summary_n!r} vs {n}"
    ok_mean, summary_mean = _parse_required_finite_number(summary.get("mean"))
    if not ok_mean:
        return f"ERROR: missing or invalid {label} summary.mean for {scenario}.{metric}"
    if n == 1:
        if summary_mean != sorted_samples[0]:
            return (
                f"ERROR: {label} summary.mean mismatch for {scenario}.{metric}: "
                f"{summary_mean!r} vs {sorted_samples[0]!r}"
            )
    elif not math.isclose(summary_mean, expected_mean, rel_tol=1e-12, abs_tol=1e-12):
        return f"ERROR: {label} summary.mean mismatch for {scenario}.{metric}: {summary_mean!r} vs {expected_mean!r}"
    ok_p95, summary_p95 = _parse_required_finite_number(summary.get("p95"))
    if not ok_p95:
        return f"ERROR: missing or invalid {label} summary.p95 for {scenario}.{metric}"
    if n == 1:
        if summary_p95 != sorted_samples[0]:
            return (
                f"ERROR: {label} summary.p95 mismatch for {scenario}.{metric}: "
                f"{summary_p95!r} vs {sorted_samples[0]!r}"
            )
    else:
        rank = (n - 1) * 0.95
        lo_p95 = sorted_samples[int(rank)]
        hi_p95 = sorted_samples[min(n - 1, math.ceil(rank))]
        if not (
            (summary_p95 >= lo_p95 or math.isclose(summary_p95, lo_p95, rel_tol=1e-12, abs_tol=1e-12))
            and (summary_p95 <= hi_p95 or math.isclose(summary_p95, hi_p95, rel_tol=1e-12, abs_tol=1e-12))
        ):
            return (
                f"ERROR: {label} summary.p95 mismatch for {scenario}.{metric}: "
                f"{summary_p95!r} not in [{lo_p95!r}, {hi_p95!r}]"
            )
    if direction == "structural_zero" or "max" in summary:
        ok_max, summary_max = _parse_required_finite_number(summary.get("max"))
        if not ok_max:
            return f"ERROR: missing or invalid {label} summary.max for {scenario}.{metric}"
        if summary_max != sorted_samples[-1]:
            return f"ERROR: {label} summary.max mismatch for {scenario}.{metric}: {summary_max!r} vs {sorted_samples[-1]!r}"
    return None


def _validate_report(label: str, report: object) -> str | None:
    if not isinstance(report, dict):
        return f"ERROR: {label} input must be a JSON object"
    scenarios = report.get("scenarios")
    if not isinstance(scenarios, dict) or not scenarios:
        return f"ERROR: {label} input must be a raw report with a non-empty 'scenarios' map"
    for s, sc in scenarios.items():
        if not isinstance(s, str) or not s or not isinstance(sc, dict):
            return f"ERROR: invalid {label} scenario payload for {s!r}"
        if "parity" in sc:
            parity = sc["parity"]
            if not isinstance(parity, dict):
                return f"ERROR: invalid {label} parity payload for {s} (expected object)"
            if "sha256" in parity and not isinstance(parity["sha256"], str):
                return f"ERROR: invalid {label} parity.sha256 for {s}: {parity['sha256']!r}"
            if "sample_outputs" in parity:
                sample_outputs = parity["sample_outputs"]
                if not isinstance(sample_outputs, list) or not all(isinstance(x, str) for x in sample_outputs):
                    return f"ERROR: invalid {label} parity.sample_outputs for {s} (expected list of strings)"
        if "metrics" in sc:
            metrics = sc["metrics"]
            if not isinstance(metrics, dict):
                return f"ERROR: {label} metrics must be a mapping for scenario {s}"
            for m, rec in metrics.items():
                if not isinstance(m, str) or not m:
                    return f"ERROR: invalid {label} metric name in scenario {s}: {m!r}"
                err = _validate_metric_record(label, s, m, rec)
                if err is not None:
                    return err
        if "counters" in sc:
            counters = sc["counters"]
            if not isinstance(counters, dict):
                return f"ERROR: {label} counters must be a mapping for scenario {s}"
            for k, v in counters.items():
                if not isinstance(k, str) or not k or isinstance(v, bool) or not isinstance(v, int):
                    return f"ERROR: invalid {label} counter {s}.{k!r}: {v!r}"
    return None


def load_json(path: str) -> dict:
    with Path(path).open("r", encoding="utf-8") as handle:
        return json.load(handle)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", help="Baseline JSON path")
    parser.add_argument("candidate", help="Candidate JSON path")
    parser.add_argument("--aa-noise", help="Optional A/A comparison JSON from identical binaries")
    parser.add_argument(
        "--allow-parity-change",
        default="",
        help="Comma-separated scenario names allowed to change parity sha256",
    )
    parser.add_argument("--json-out", help="Write structured comparison JSON to this path")
    args = parser.parse_args()

    base = load_json(args.baseline)
    cand = load_json(args.candidate)
    for label, report in (("baseline", base), ("candidate", cand)):
        err = _validate_report(label, report)
        if err is not None:
            print(err, file=sys.stderr)
            return 2

    base_scenarios = base["scenarios"]
    cand_scenarios = cand["scenarios"]

    base_schema = base.get("schema_version")
    cand_schema = cand.get("schema_version")
    if (
        isinstance(base_schema, bool)
        or not isinstance(base_schema, int)
        or isinstance(cand_schema, bool)
        or not isinstance(cand_schema, int)
        or base_schema != cand_schema
    ):
        print(
            f"ERROR: invalid or mismatched schema_version: {base_schema!r} vs {cand_schema!r}",
            file=sys.stderr,
        )
        return 2

    aa_noise_map: dict[tuple[str, str], tuple[float | None, float | None, str | None, str | None]] = {}
    if args.aa_noise:
        aa = load_json(args.aa_noise)
        if not isinstance(aa, dict):
            print("ERROR: A/A noise input must be a JSON object", file=sys.stderr)
            return 2
        aa_schema = aa.get("schema_version")
        if isinstance(aa_schema, bool) or aa_schema != base.get("schema_version"):
            print(
                f"ERROR: A/A noise schema_version mismatch: {aa_schema!r} vs {base.get('schema_version')!r}",
                file=sys.stderr,
            )
            return 2
        if "metrics" not in aa or not isinstance(aa["metrics"], list):
            print("ERROR: A/A noise input must contain a top-level 'metrics' list", file=sys.stderr)
            return 2
        for row in aa["metrics"]:
            if not isinstance(row, dict):
                print("ERROR: invalid A/A noise metric row (expected object)", file=sys.stderr)
                return 2
            scenario = row.get("scenario")
            metric = row.get("metric")
            if not isinstance(scenario, str) or not scenario or not isinstance(metric, str) or not metric:
                print(
                    "ERROR: invalid A/A noise metric row (scenario and metric must be non-empty strings)",
                    file=sys.stderr,
                )
                return 2
            key = (scenario, metric)
            if key in aa_noise_map:
                print(
                    f"ERROR: duplicate A/A noise row for {scenario}.{metric}",
                    file=sys.stderr,
                )
                return 2
            if "unit" in row:
                aa_unit = row["unit"]
                if not isinstance(aa_unit, str):
                    print(f"ERROR: invalid A/A noise unit for {scenario}.{metric}: {aa_unit!r}", file=sys.stderr)
                    return 2
            else:
                aa_unit = None
            if "direction" in row:
                aa_dir = row["direction"]
                if not isinstance(aa_dir, str) or aa_dir not in VALID_DIRECTIONS:
                    print(f"ERROR: invalid A/A noise direction for {scenario}.{metric}: {aa_dir!r}", file=sys.stderr)
                    return 2
            else:
                aa_dir = None
            rel_ok, parsed_rel = _parse_optional_finite_number(row.get("rel_delta_pct"))
            if not rel_ok:
                print(
                    f"ERROR: invalid A/A noise rel_delta_pct for {scenario}.{metric}: {row.get('rel_delta_pct')!r}",
                    file=sys.stderr,
                )
                return 2
            abs_ok, parsed_abs = _parse_optional_finite_number(row.get("abs_delta"))
            if not abs_ok:
                print(
                    f"ERROR: invalid A/A noise abs_delta for {scenario}.{metric}: {row.get('abs_delta')!r}",
                    file=sys.stderr,
                )
                return 2
            aa_noise_map[key] = (parsed_rel, parsed_abs, aa_unit, aa_dir)

    allowed_parity = {s.strip() for s in args.allow_parity_change.split(",") if s.strip()}

    warnings: list[str] = []
    if base.get("build_config") != cand.get("build_config"):
        warnings.append(f"build_config differs: {base.get('build_config')} vs {cand.get('build_config')}")
    if base.get("host_arch") != cand.get("host_arch"):
        warnings.append(f"host_arch differs: {base.get('host_arch')} vs {cand.get('host_arch')}")

    shared_scenarios = [s for s in base_scenarios if s in cand_scenarios]

    for s in shared_scenarios:
        bm = base_scenarios[s].get("metrics", {})
        cm = cand_scenarios[s].get("metrics", {})
        for m in bm:
            if m not in cm:
                continue
            b_unit = bm[m].get("unit", "")
            c_unit = cm[m].get("unit", "")
            if b_unit != c_unit:
                print(
                    f"ERROR: metric unit mismatch for {s}.{m}: {b_unit!r} vs {c_unit!r}",
                    file=sys.stderr,
                )
                return 2
            b_dir = bm[m].get("direction", "lower_is_better")
            c_dir = cm[m].get("direction", "lower_is_better")
            if b_dir != c_dir:
                print(
                    f"ERROR: metric direction mismatch for {s}.{m}: {b_dir!r} vs {c_dir!r}",
                    file=sys.stderr,
                )
                return 2
            key = (s, m)
            if key in aa_noise_map:
                _, aa_abs_val, aa_unit, aa_dir = aa_noise_map[key]
                if (aa_unit is not None or aa_abs_val is not None) and aa_unit != b_unit:
                    print(
                        f"ERROR: A/A noise unit mismatch for {s}.{m}: {aa_unit!r} vs {b_unit!r}",
                        file=sys.stderr,
                    )
                    return 2
                if aa_dir is not None and aa_dir != b_dir:
                    print(
                        f"ERROR: A/A noise direction mismatch for {s}.{m}: {aa_dir!r} vs {b_dir!r}",
                        file=sys.stderr,
                    )
                    return 2
            b_mean_val = float(bm[m]["summary"]["mean"])
            c_mean_val = float(cm[m]["summary"]["mean"])
            delta_val = c_mean_val - b_mean_val
            b_raw = [float(x) for x in bm[m]["raw_samples"]]
            c_raw = [float(x) for x in cm[m]["raw_samples"]]
            if not (
                math.isfinite(delta_val)
                and math.isfinite(max(c_raw) - min(b_raw))
                and math.isfinite(min(c_raw) - max(b_raw))
            ):
                print(
                    f"ERROR: metric delta overflow for {s}.{m}",
                    file=sys.stderr,
                )
                return 2
            if abs(b_mean_val) > 1e-12:
                try:
                    rel_val = delta_val / abs(b_mean_val) * 100.0
                except OverflowError:
                    rel_val = math.inf
                if not math.isfinite(rel_val):
                    print(
                        f"ERROR: metric relative percentage overflow for {s}.{m}",
                        file=sys.stderr,
                    )
                    return 2

    parity_failures: list[str] = []
    missing_metrics: list[str] = []
    regressions: list[str] = []
    metric_rows: list[dict] = []
    counter_rows: list[dict] = []

    print(
        f"# Performance Comparison: `{base.get('git_rev', '?')}` ({base.get('build_config')}) -> "
        f"`{cand.get('git_rev', '?')}` ({cand.get('build_config')})\n"
    )
    if warnings:
        for w in warnings:
            print(f"> [!WARNING] {w}")
        print()

    print("## Parity Gate\n")
    print("| Scenario | Baseline SHA256 | Candidate SHA256 | Status |")
    print("|---|---|---|---|")
    for s in base_scenarios:
        bp = base_scenarios[s].get("parity", {})
        b_sha = bp.get("sha256", "") if isinstance(bp, dict) else ""
        if s not in cand_scenarios:
            c_sha = ""
            status = "MISSING"
            parity_failures.append(s)
        else:
            cp = cand_scenarios[s].get("parity", {})
            c_sha = cp.get("sha256", "") if isinstance(cp, dict) else ""
            if not b_sha or not c_sha:
                if s in allowed_parity:
                    status = "MISSING SHA256 (ALLOWED)"
                else:
                    status = "MISSING_SHA256"
                    parity_failures.append(s)
            elif b_sha == c_sha:
                status = "PASS"
            elif s in allowed_parity:
                status = "CHANGED (ALLOWED)"
            else:
                status = "FAIL"
                parity_failures.append(s)
        base_cell = f"`{b_sha[:12]}`" if b_sha else "*(missing)*"
        cand_cell = f"`{c_sha[:12]}`" if c_sha else "*(missing)*"
        print(f"| `{s}` | {base_cell} | {cand_cell} | **{status}** |")

    if parity_failures:
        print("\n### Parity Diffs")
        for s in parity_failures:
            b_samples = base_scenarios[s].get("parity", {}).get("sample_outputs", [])
            c_samples = cand_scenarios.get(s, {}).get("parity", {}).get("sample_outputs", [])
            diff = "\n".join(
                difflib.unified_diff(b_samples, c_samples, fromfile=f"{s}:base", tofile=f"{s}:cand", lineterm="")
            )
            print(f"\n```diff\n{diff or '(sample outputs unchanged or scenario missing; full sha256 differs)'}\n```")

    print("\n## Metrics\n")
    print("| Scenario | Metric | Unit | Base Mean (p95) | Cand Mean (p95) | Delta | 95% CI (Mean) | Verdict |")
    print("|---|---|---|---:|---:|---:|---:|---|")

    for s in shared_scenarios:
        bm = base_scenarios[s].get("metrics", {})
        cm = cand_scenarios[s].get("metrics", {})
        for m in bm:
            if m not in cm:
                missing_metrics.append(f"{s}.{m}")
                b_rec = bm[m]
                unit = b_rec.get("unit", "")
                direction = b_rec.get("direction", "lower_is_better")
                b_sum = b_rec["summary"]
                b_mean = float(b_sum["mean"])
                b_p95 = float(b_sum["p95"])
                metric_rows.append(
                    {
                        "scenario": s,
                        "metric": m,
                        "unit": unit,
                        "direction": direction,
                        "base_mean": b_mean,
                        "base_p95": b_p95,
                        "cand_mean": None,
                        "cand_p95": None,
                        "abs_delta": None,
                        "rel_delta_pct": None,
                        "ci95_low": None,
                        "ci95_high": None,
                        "verdict": "MISSING",
                    }
                )
                print(
                    f"| `{s}` | `{m}` | {unit} | "
                    f"{b_mean:.3f} ({b_p95:.3f}) | *(missing)* | n/a | n/a | **MISSING** |"
                )
                continue
            b_rec = bm[m]
            c_rec = cm[m]
            unit = c_rec.get("unit", "")
            direction = c_rec.get("direction", "lower_is_better")
            b_samples = [float(x) for x in b_rec["raw_samples"]]
            c_samples = [float(x) for x in c_rec["raw_samples"]]
            b_sum = b_rec["summary"]
            c_sum = c_rec["summary"]
            b_mean = float(b_sum["mean"])
            c_mean = float(c_sum["mean"])
            b_p95 = float(b_sum["p95"])
            c_p95 = float(c_sum["p95"])
            delta = c_mean - b_mean
            rel_pct: float | None = (delta / abs(b_mean) * 100.0) if abs(b_mean) > 1e-12 else None
            ci_lo, ci_hi = bootstrap_mean_delta_ci(b_samples, c_samples)
            aa_entry = aa_noise_map.get((s, m))
            aa_rel_floor = aa_entry[0] if aa_entry is not None else None
            aa_abs_floor = aa_entry[1] if aa_entry is not None else None
            if rel_pct is None:
                aa_noise_ok = (aa_abs_floor is None) or _exceeds_floor(abs(delta), aa_abs_floor)
            elif aa_rel_floor is not None:
                aa_noise_ok = _exceeds_floor(abs(rel_pct), aa_rel_floor)
            elif aa_abs_floor is not None:
                aa_noise_ok = _exceeds_floor(abs(delta), aa_abs_floor)
            else:
                aa_noise_ok = True

            ci_strictly_positive = ci_lo > 0 and ci_hi > 0
            ci_strictly_negative = ci_lo < 0 and ci_hi < 0
            ms_floor_ok = (unit != "ms") or _meets_threshold(abs(delta), 1.0)
            if direction == "structural_zero":
                c_max = float(c_sum["max"])
                b_max = float(b_sum["max"])
                if c_max == 0 and b_max > 0:
                    verdict = "PASS_STRUCTURAL"
                elif c_max > b_max:
                    verdict = "REGRESSION"
                    regressions.append(f"{s}.{m}")
                elif c_max == 0:
                    verdict = "ZERO"
                else:
                    verdict = "NEUTRAL"
            elif len(b_samples) < 3 or len(c_samples) < 3:
                verdict = "DESCRIPTIVE"
            elif direction == "higher_is_better":
                if rel_pct is None:
                    if delta > 0 and _meets_threshold(delta, 0.10) and ci_strictly_positive and aa_noise_ok and ms_floor_ok:
                        verdict = "IMPROVED"
                    elif delta < 0 and _meets_threshold(-delta, 0.10) and ci_strictly_negative and aa_noise_ok and ms_floor_ok:
                        verdict = "REGRESSION"
                        regressions.append(f"{s}.{m}")
                    else:
                        verdict = "NEUTRAL"
                elif rel_pct > 0 and _meets_threshold(rel_pct, 10.0) and ci_strictly_positive and aa_noise_ok and ms_floor_ok:
                    verdict = "IMPROVED"
                elif rel_pct < 0 and _meets_threshold(-rel_pct, 10.0) and ci_strictly_negative and aa_noise_ok and ms_floor_ok:
                    verdict = "REGRESSION"
                    regressions.append(f"{s}.{m}")
                else:
                    verdict = "NEUTRAL"
            else:  # lower_is_better
                if rel_pct is None:
                    if delta > 0 and _meets_threshold(delta, 0.10) and ci_strictly_positive and aa_noise_ok and ms_floor_ok:
                        verdict = "REGRESSION"
                        regressions.append(f"{s}.{m}")
                    elif delta < 0 and _meets_threshold(-delta, 0.10) and ci_strictly_negative and aa_noise_ok and ms_floor_ok:
                        verdict = "IMPROVED"
                    else:
                        verdict = "NEUTRAL"
                elif rel_pct < 0 and _meets_threshold(-rel_pct, 10.0) and ci_strictly_negative and aa_noise_ok and ms_floor_ok:
                    verdict = "IMPROVED"
                elif rel_pct > 0 and _meets_threshold(rel_pct, 10.0) and ci_strictly_positive and aa_noise_ok and ms_floor_ok:
                    verdict = "REGRESSION"
                    regressions.append(f"{s}.{m}")
                else:
                    verdict = "NEUTRAL"

            metric_rows.append(
                {
                    "scenario": s,
                    "metric": m,
                    "unit": unit,
                    "direction": direction,
                    "base_mean": b_mean,
                    "base_p95": b_p95,
                    "cand_mean": c_mean,
                    "cand_p95": c_p95,
                    "abs_delta": delta,
                    "rel_delta_pct": rel_pct,
                    "ci95_low": ci_lo,
                    "ci95_high": ci_hi,
                    "verdict": verdict,
                }
            )
            rel_str = f"{rel_pct:+.1f}%" if rel_pct is not None else "n/a"
            print(
                f"| `{s}` | `{m}` | {unit} | "
                f"{b_mean:.3f} ({b_p95:.3f}) | {c_mean:.3f} ({c_p95:.3f}) | "
                f"{delta:+.3f} ({rel_str}) | [{ci_lo:+.3f}, {ci_hi:+.3f}] | **{verdict}** |"
            )

    print("\n## Counters\n")
    print("| Scenario | Counter | Base | Cand | Delta |")
    print("|---|---|---:|---:|---:|")
    for s in shared_scenarios:
        bc = base_scenarios[s].get("counters", {})
        cc = cand_scenarios[s].get("counters", {})
        for k in bc:
            if k not in cc:
                continue
            bv, cv = int(bc[k]), int(cc[k])
            counter_rows.append({"scenario": s, "counter": k, "base": bv, "cand": cv, "delta": cv - bv})
            print(f"| `{s}` | `{k}` | {bv:,} | {cv:,} | {cv - bv:+,} |")

    summary_payload = {
        "schema_version": base_schema,
        "baseline_rev": base.get("git_rev"),
        "candidate_rev": cand.get("git_rev"),
        "parity_failures": parity_failures,
        "missing_metrics": missing_metrics,
        "regressions": regressions,
        "metrics": metric_rows,
        "counters": counter_rows,
    }
    if args.json_out:
        out = Path(args.json_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(summary_payload, indent=2, sort_keys=True, allow_nan=False), encoding="utf-8")

    if parity_failures:
        print(f"\nOVERALL: FAIL (PARITY mismatch in {parity_failures})")
        return 1
    if missing_metrics:
        print(f"\nOVERALL: FAIL (MISSING metrics in {missing_metrics})")
        return 1
    if regressions:
        print(f"\nOVERALL: FAIL (REGRESSION in {regressions})")
        return 1
    print("\nOVERALL: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
