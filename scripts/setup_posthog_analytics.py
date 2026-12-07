#!/usr/bin/env python3
"""Configure and verify PostHog analytics for Resonant App (126178) & Resonant Site (123161).

Required environment variable:
  POSTHOG_PERSONAL_API_KEY=phx_...

Optional environment variables:
  POSTHOG_HOST=https://eu.posthog.com
  POSTHOG_APP_PROJECT_ID=126178
  POSTHOG_SITE_PROJECT_ID=123161

Modes:
  --verify-queries   Run all 24 PostHog queries (10 fixed Resonant-App tiles +
                     14 Resonant-Site tiles) against live EU data and confirm
                     each returns HTTP 200 with zero query errors. Works with a
                     read-only personal API key (`query:read`).
  --apply            Idempotently apply project settings, health-issue
                     dismissals, actions, cohorts, dashboard pinning, and all
                     24+ insight definitions across both projects, then refresh
                     and verify every insight. Requires write scopes:
                     project:write, dashboard:write, insight:write,
                     action:write, cohort:write, health_issue:write, query:read.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

HOST = os.environ.get("POSTHOG_HOST", "https://eu.posthog.com").rstrip("/")
APP_PROJECT_ID = int(os.environ.get("POSTHOG_APP_PROJECT_ID", "126178"))
SITE_PROJECT_ID = int(os.environ.get("POSTHOG_SITE_PROJECT_ID", "123161"))

FOUNDER_GROWTH_OS_DASHBOARD_ID = 602292
LIFETIME_WORDS_INSIGHT_ID = 4207995
SITE_DEFAULT_DASHBOARD_ID = 512605
SITE_DASHBOARD_NAME = "Founder Growth OS — Site"

SITE_HOST_HOGQL_FILTER = (
    "coalesce(toString(properties.`$host`), '') NOT LIKE '%.workers.dev' "
    "AND coalesce(toString(properties.`$host`), '') NOT LIKE 'localhost%' "
    "AND coalesce(toString(properties.`$host`), '') NOT LIKE '127.0.0.1%'"
)
PROD_APP_ENV_HOGQL_FILTER = (
    "coalesce(nullIf(toString(properties.app_environment), ''), 'production') != 'development'"
)


def api_request(method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
    token = os.environ.get("POSTHOG_PERSONAL_API_KEY", "").strip()
    if not token:
        raise SystemExit(
            "Missing POSTHOG_PERSONAL_API_KEY. Export an EU PostHog personal API key before running."
        )

    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        f"{HOST}{path}",
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            raw = response.read().decode("utf-8")
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as error:
        detail = error.read().decode("utf-8", errors="replace")
        raise SystemExit(f"PostHog API {method} {path} failed ({error.code}): {detail}") from error


def hogql_table_node(sql: str, display: str = "ActionsTable") -> dict[str, Any]:
    return {
        "kind": "DataVisualizationNode",
        "source": {
            "kind": "HogQLQuery",
            "query": sql,
        },
        "display": display,
    }


def _bool_safe_int_sum(prop: str, alias: str | None = None) -> str:
    col_alias = alias or prop
    raw_expr = f"JSONExtractRaw(properties, '{prop}')"
    return (
        f"sum(if({raw_expr} = 'true', 1, "
        f"toFloatOrZero(replaceRegexpAll({raw_expr}, '^\"|\"$', '')))) AS `{col_alias}`"
    )


def vocab_boost_summary_sql(columns: list[tuple[str, str]]) -> str:
    selects = ",\n  ".join(["count() AS events"] + [_bool_safe_int_sum(p, a) for p, a in columns])
    return (
        "SELECT\n"
        f"  {selects}\n"
        "FROM events\n"
        "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
        "  AND event = 'vocabulary_boost_attempt_v1'\n"
        "  AND properties.analytics_source = 'resonant_swift'\n"
        f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
        "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')"
    )


def app_fixed_insights() -> list[dict[str, Any]]:
    return [
        {
            "id": 5278652,
            "name": "Release – Swift Vocab Boost: Attempt Total + Skip Counts (30d)",
            "description": (
                "vocabulary_boost_attempt_v1 schema_version=1 (including historical "
                "boolean-serialized 0/1 values). SUM of attempt_total_count and initial "
                "skip_*_count properties, analytics_source=resonant_swift."
            ),
            "tags": ["release", "swift", "vocab-boost", "product-truth"],
            "query": hogql_table_node(
                vocab_boost_summary_sql([
                    ("attempt_total_count", "attempt_total_count"),
                    ("skip_disabled_count", "skip_disabled_count"),
                    ("skip_unsupported_adapter_count", "skip_unsupported_adapter_count"),
                    ("skip_disk_backed_long_form_count", "skip_disk_backed_long_form_count"),
                    ("skip_low_latency_mode_count", "skip_low_latency_mode_count"),
                    ("skip_unsupported_language_count", "skip_unsupported_language_count"),
                ])
            ),
        },
        {
            "id": 5278660,
            "name": "Release – Swift Vocab Boost: Skip Counts Part 2 (30d)",
            "description": (
                "vocabulary_boost_attempt_v1 schema_version=1 (including historical "
                "boolean-serialized 0/1 values). SUM of remaining skip_*_count properties, "
                "analytics_source=resonant_swift."
            ),
            "tags": ["release", "swift", "vocab-boost", "product-truth"],
            "query": hogql_table_node(
                vocab_boost_summary_sql([
                    ("skip_language_detection_uncertain_count", "skip_language_detection_uncertain_count"),
                    ("skip_missing_token_timings_count", "skip_missing_token_timings_count"),
                    ("skip_empty_transcript_count", "skip_empty_transcript_count"),
                    ("skip_no_eligible_terms_count", "skip_no_eligible_terms_count"),
                    ("skip_model_unavailable_count", "skip_model_unavailable_count"),
                    ("skip_cancelled_count", "skip_cancelled_count"),
                ])
            ),
        },
        {
            "id": 5278661,
            "name": "Release – Swift Vocab Boost: Explicit English Outcomes (30d)",
            "description": (
                "vocabulary_boost_attempt_v1 schema_version=1 (including historical "
                "boolean-serialized 0/1 values). SUM of attempt_explicit_english_*_count "
                "outcome properties, analytics_source=resonant_swift."
            ),
            "tags": ["release", "swift", "vocab-boost", "product-truth"],
            "query": hogql_table_node(
                vocab_boost_summary_sql([
                    ("attempt_explicit_english_no_change_count", "explicit_english_no_change"),
                    ("attempt_explicit_english_applied_count", "explicit_english_applied"),
                    ("attempt_explicit_english_vetoed_count", "explicit_english_vetoed"),
                    (
                        "attempt_explicit_english_processing_failure_count",
                        "explicit_english_processing_failure",
                    ),
                ])
            ),
        },
        {
            "id": 5278662,
            "name": "Release – Swift Vocab Boost: Automatic Conditional Outcomes (30d)",
            "description": (
                "vocabulary_boost_attempt_v1 schema_version=1 (including historical "
                "boolean-serialized 0/1 values). SUM of attempt_automatic_conditional_*_count "
                "outcome properties, analytics_source=resonant_swift."
            ),
            "tags": ["release", "swift", "vocab-boost", "product-truth"],
            "query": hogql_table_node(
                vocab_boost_summary_sql([
                    ("attempt_automatic_conditional_no_change_count", "automatic_conditional_no_change"),
                    ("attempt_automatic_conditional_applied_count", "automatic_conditional_applied"),
                    ("attempt_automatic_conditional_vetoed_count", "automatic_conditional_vetoed"),
                    (
                        "attempt_automatic_conditional_processing_failure_count",
                        "automatic_conditional_processing_failure",
                    ),
                ])
            ),
        },
        {
            "id": 5278654,
            "name": "Release – Swift Model Prepare Success Latency (30d)",
            "description": (
                "model_prepare_succeeded schema_version=1, analytics_source=resonant_swift "
                "(matches both numeric 1 and historical boolean-serialized true). p50 and p95 "
                "of duration_ms broken down by source, model_family, and phase."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  coalesce(toString(properties.model_family), '<null>') AS model_family,\n"
                "  coalesce(toString(properties.phase), '<null>') AS phase,\n"
                "  count() AS completions,\n"
                "  round(quantile(0.5)(toFloatOrZero(toString(properties.duration_ms)))) AS p50_duration_ms,\n"
                "  round(quantile(0.95)(toFloatOrZero(toString(properties.duration_ms)))) AS p95_duration_ms\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'model_prepare_succeeded'\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY source, model_family, phase\n"
                "ORDER BY completions DESC\n"
                "LIMIT 100"
            ),
        },
        {
            "id": 5278655,
            "name": "Release – Swift Model Readiness (30d)",
            "description": (
                "model_prepare_started/succeeded/failed counts and computed success_rate_pct "
                "grouped by source and model_family, schema_version=1 (including historical "
                "boolean-serialized true), analytics_source=resonant_swift."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  coalesce(toString(properties.model_family), '<null>') AS model_family,\n"
                "  countIf(event = 'model_prepare_started') AS started,\n"
                "  countIf(event = 'model_prepare_succeeded') AS succeeded,\n"
                "  countIf(event = 'model_prepare_failed') AS failed,\n"
                "  round(100.0 * countIf(event = 'model_prepare_succeeded') / nullIf(countIf(event = 'model_prepare_started'), 0), 1) AS success_rate_pct\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('model_prepare_started', 'model_prepare_succeeded', 'model_prepare_failed')\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY source, model_family\n"
                "ORDER BY started DESC\n"
                "LIMIT 100"
            ),
        },
        {
            "id": 5278658,
            "name": "Release – Swift Model Prepare Failures by Source × Error (30d)",
            "description": (
                "model_prepare_failed schema_version=1 (including historical boolean-serialized "
                "true), analytics_source=resonant_swift. Count broken down by source and error_kind."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  coalesce(toString(properties.error_kind), '<null>') AS error_kind,\n"
                "  count() AS failure_count\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'model_prepare_failed'\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY source, error_kind\n"
                "ORDER BY failure_count DESC\n"
                "LIMIT 100"
            ),
        },
        {
            "id": 5278659,
            "name": "Release – Swift Model Prepare Failures by Family × Phase × Error (30d)",
            "description": (
                "model_prepare_failed schema_version=1 (including historical boolean-serialized "
                "true), analytics_source=resonant_swift. Count broken down by model_family, phase, and error_kind."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.model_family), '<null>') AS model_family,\n"
                "  coalesce(toString(properties.phase), '<null>') AS phase,\n"
                "  coalesce(toString(properties.error_kind), '<null>') AS error_kind,\n"
                "  count() AS failure_count\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'model_prepare_failed'\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY model_family, phase, error_kind\n"
                "ORDER BY failure_count DESC\n"
                "LIMIT 100"
            ),
        },
        {
            "id": 5278712,
            "name": "Release – Swift Model Prepare Latency by Download and Recovery (30d)",
            "description": (
                "model_prepare_succeeded schema_version=1 (including historical boolean-serialized "
                "true), analytics_source=resonant_swift. p50 and p95 duration_ms by download_required, recovery_used, and source."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  if(JSONExtractRaw(properties, 'download_required') IN ('true', '1', '\"true\"'), 'true', 'false') AS download_required,\n"
                "  if(JSONExtractRaw(properties, 'recovery_used') IN ('true', '1', '\"true\"'), 'true', 'false') AS recovery_used,\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  count() AS completions,\n"
                "  round(quantile(0.5)(toFloatOrZero(toString(properties.duration_ms)))) AS p50_duration_ms,\n"
                "  round(quantile(0.95)(toFloatOrZero(toString(properties.duration_ms)))) AS p95_duration_ms\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'model_prepare_succeeded'\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY download_required, recovery_used, source\n"
                "ORDER BY completions DESC\n"
                "LIMIT 100"
            ),
        },
        {
            "id": 5278713,
            "name": "Release – Swift Model Prepare Download and Recovery Shares (30d)",
            "description": (
                "Terminal model_prepare events (succeeded + failed) schema_version=1 (including "
                "historical boolean-serialized values), analytics_source=resonant_swift. Download, "
                "recovery, and retry totals broken down by source and model_family."
            ),
            "tags": ["release", "swift", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  coalesce(toString(properties.model_family), '<null>') AS model_family,\n"
                "  countIf(event = 'model_prepare_succeeded') AS succeeded,\n"
                "  countIf(event = 'model_prepare_failed') AS failed,\n"
                "  countIf(JSONExtractRaw(properties, 'download_required') IN ('true', '1', '\"true\"')) AS download_required_count,\n"
                "  countIf(JSONExtractRaw(properties, 'recovery_used') IN ('true', '1', '\"true\"')) AS recovery_used_count,\n"
                f"  {_bool_safe_int_sum('download_retry_count', 'download_retry_count_sum')},\n"
                "  round(100.0 * countIf(JSONExtractRaw(properties, 'download_required') IN ('true', '1', '\"true\"')) / nullIf(count(), 0), 1) AS download_required_share_pct,\n"
                "  round(100.0 * countIf(JSONExtractRaw(properties, 'recovery_used') IN ('true', '1', '\"true\"')) / nullIf(count(), 0), 1) AS recovery_used_share_pct\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('model_prepare_succeeded', 'model_prepare_failed')\n"
                "  AND properties.analytics_source = 'resonant_swift'\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY source, model_family\n"
                "ORDER BY (succeeded + failed) DESC\n"
                "LIMIT 100"
            ),
        },
    ]


def app_product_health_insights() -> list[dict[str, Any]]:
    return [
        {
            "name": "Desktop Source & Platform Coverage Health (30d)",
            "description": (
                "Monitors event volume, active installs/users, SDK versions, and last-seen timestamps "
                "across macOS (resonant_swift) and Windows (resonant_windows)."
            ),
            "tags": ["founder-growth-os", "desktop", "source-health", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.app_version), '<missing>') AS app_version,\n"
                "  coalesce(toString(properties.`$lib`), '<missing>') AS sdk,\n"
                "  count() AS events,\n"
                "  uniq(coalesce(nullIf(toString(properties.install_id), ''), toString(person_id))) AS unique_installs_or_users,\n"
                "  max(timestamp) AS last_seen\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY analytics_source, platform_family, app_version, sdk\n"
                "ORDER BY events DESC\n"
                "LIMIT 60"
            ),
        },
        {
            "name": "Desktop Stability — Sessions, Clean Exit Rate & Capture Recovery (30d)",
            "description": (
                "Tracks launch sessions, clean app_quit rate, prior unclean exits, interrupted capture "
                "recoveries/failures, and history store quarantines across macOS and Windows."
            ),
            "tags": ["founder-growth-os", "desktop", "stability", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.app_version), '<missing>') AS app_version,\n"
                "  countIf(event = 'app_launched') AS launches,\n"
                "  countIf(event = 'app_quit') AS clean_quits,\n"
                "  countIf(event = 'app_launched' AND JSONExtractRaw(properties, 'previous_session_unclean_exit') IN ('true', '1', '\"true\"')) AS unclean_prior_exits,\n"
                "  round(100.0 * (countIf(event = 'app_launched') - countIf(event = 'app_launched' AND JSONExtractRaw(properties, 'previous_session_unclean_exit') IN ('true', '1', '\"true\"'))) / nullIf(countIf(event = 'app_launched'), 0), 1) AS clean_session_rate_pct,\n"
                "  countIf(event = 'interrupted_capture_recovered') AS captures_recovered,\n"
                "  countIf(event = 'interrupted_capture_recovery_failed') AS recovery_failures,\n"
                "  countIf(event = 'history_store_quarantined') AS store_quarantines\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('app_launched', 'app_quit', 'interrupted_capture_recovered', 'interrupted_capture_recovery_failed', 'history_store_quarantined')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY analytics_source, platform_family, app_version\n"
                "ORDER BY launches DESC\n"
                "LIMIT 50"
            ),
        },
        {
            "name": "Desktop Dictation Reliability & Latency Breakdown (30d)",
            "description": (
                "Dictation starts, completions, errors, unrecognized audio, delivery failures/recoveries, "
                "completion/error/delivery-fail rates, and p50/p95 stage latencies by platform, version, and model family."
            ),
            "tags": ["founder-growth-os", "desktop", "dictation", "latency", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.app_version), '<missing>') AS app_version,\n"
                "  coalesce(\n"
                "    nullIf(toString(properties.model_family), ''),\n"
                "    multiIf(\n"
                "      positionCaseInsensitive(coalesce(toString(properties.model), ''), 'parakeet') > 0 OR positionCaseInsensitive(coalesce(toString(properties.model), ''), 'fluid') > 0, 'parakeet',\n"
                "      positionCaseInsensitive(coalesce(toString(properties.model), ''), 'qwen') > 0, 'qwen3',\n"
                "      positionCaseInsensitive(coalesce(toString(properties.model), ''), 'cohere') > 0, 'cohere',\n"
                "      nullIf(toString(properties.model), '') IS NOT NULL, 'other',\n"
                "      '<unknown>'\n"
                "    )\n"
                "  ) AS model_family,\n"
                "  countIf(event = 'dictation_started') AS started,\n"
                "  countIf(event = 'dictation_completed') AS completed,\n"
                "  countIf(event = 'dictation_error') AS errors,\n"
                "  countIf(event = 'dictation_audio_unrecognized') AS unrecognized,\n"
                "  countIf(event = 'dictation_delivery_failed') AS delivery_failed,\n"
                "  countIf(event = 'dictation_delivery_recovered') AS delivery_recovered,\n"
                "  round(100.0 * countIf(event = 'dictation_completed') / nullIf(countIf(event = 'dictation_started'), 0), 1) AS completion_rate_pct,\n"
                "  round(100.0 * countIf(event = 'dictation_error') / nullIf(countIf(event = 'dictation_started'), 0), 1) AS error_rate_pct,\n"
                "  round(100.0 * countIf(event = 'dictation_delivery_failed') / nullIf(countIf(event = 'dictation_completed') + countIf(event = 'dictation_delivery_failed'), 0), 1) AS delivery_fail_pct,\n"
                "  round(quantile(0.5)(if(properties.total_ms IS NOT NULL, toFloatOrNull(toString(properties.total_ms)), NULL))) AS p50_total_ms,\n"
                "  round(quantile(0.95)(if(properties.total_ms IS NOT NULL, toFloatOrNull(toString(properties.total_ms)), NULL))) AS p95_total_ms,\n"
                "  round(quantile(0.5)(if(properties.transcription_ms IS NOT NULL, toFloatOrNull(toString(properties.transcription_ms)), NULL))) AS p50_transcription_ms,\n"
                "  round(quantile(0.95)(if(properties.transcription_ms IS NOT NULL, toFloatOrNull(toString(properties.transcription_ms)), NULL))) AS p95_transcription_ms,\n"
                "  round(quantile(0.5)(if(properties.post_process_ms IS NOT NULL, toFloatOrNull(toString(properties.post_process_ms)), NULL))) AS p50_postproc_ms,\n"
                "  round(quantile(0.5)(if(properties.paste_ms IS NOT NULL, toFloatOrNull(toString(properties.paste_ms)), NULL))) AS p50_paste_ms\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('dictation_started', 'dictation_completed', 'dictation_error', 'dictation_audio_unrecognized', 'dictation_delivery_failed', 'dictation_delivery_recovered', 'dictation_latency_v2')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY analytics_source, platform_family, app_version, model_family\n"
                "ORDER BY started DESC, completed DESC\n"
                "LIMIT 60"
            ),
        },
        {
            "name": "Desktop Dictation Failure & Error Taxonomy (30d)",
            "description": (
                "Privacy-safe breakdown of dictation errors, delivery failures, unrecognized audio, and silent "
                "cancels grouped by platform, stage, closed failure kind, and model family."
            ),
            "tags": ["founder-growth-os", "desktop", "dictation", "reliability", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  event,\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(nullIf(toString(properties.stage), ''), '<none>') AS stage,\n"
                "  coalesce(nullIf(toString(properties.error_kind), ''), nullIf(toString(properties.error_type), ''), nullIf(toString(properties.reason), ''), '<unspecified>') AS failure_kind,\n"
                "  coalesce(nullIf(toString(properties.model_family), ''), nullIf(toString(properties.model), ''), '<unknown>') AS model_family,\n"
                "  count() AS failures\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('dictation_error', 'dictation_delivery_failed', 'dictation_audio_unrecognized', 'dictation_silent_cancel')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY event, analytics_source, platform_family, stage, failure_kind, model_family\n"
                "ORDER BY failures DESC\n"
                "LIMIT 60"
            ),
        },
        {
            "name": "Desktop Meetings Reliability, Audio Health & Summary Latency (30d)",
            "description": (
                "Meeting recording starts/completions/errors, system-audio silence and recovery counts, "
                "completion rates, median meeting duration, and p50/p95 summary latency across macOS and Windows."
            ),
            "tags": ["founder-growth-os", "desktop", "meetings", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.app_version), '<missing>') AS app_version,\n"
                "  coalesce(nullIf(toString(properties.backend), ''), '<unknown>') AS backend,\n"
                "  countIf(event = 'meeting_recording_started') AS started,\n"
                "  countIf(event = 'meeting_recording_completed') AS completed,\n"
                "  countIf(event = 'meeting_recording_error') AS errors,\n"
                "  countIf(event = 'meeting_system_audio_silent') AS system_audio_silent,\n"
                "  countIf(event = 'meeting_system_audio_recovered') AS system_audio_recovered,\n"
                "  countIf(event = 'meeting_summary_generated') AS summaries_generated,\n"
                "  round(100.0 * countIf(event = 'meeting_recording_completed') / nullIf(countIf(event = 'meeting_recording_started'), 0), 1) AS completion_rate_pct,\n"
                "  round(100.0 * countIf(event = 'meeting_system_audio_silent') / nullIf(countIf(event = 'meeting_recording_started'), 0), 1) AS system_silence_rate_pct,\n"
                "  round(quantile(0.5)(if(event = 'meeting_recording_completed' AND properties.duration_seconds IS NOT NULL, toFloatOrNull(toString(properties.duration_seconds)), NULL)), 1) AS p50_duration_s,\n"
                "  round(quantile(0.5)(if(event = 'meeting_summary_generated' AND properties.latency_ms IS NOT NULL, toFloatOrNull(toString(properties.latency_ms)), NULL))) AS p50_summary_ms,\n"
                "  round(quantile(0.95)(if(event = 'meeting_summary_generated' AND properties.latency_ms IS NOT NULL, toFloatOrNull(toString(properties.latency_ms)), NULL))) AS p95_summary_ms\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('meeting_recording_started', 'meeting_recording_completed', 'meeting_recording_error', 'meeting_system_audio_silent', 'meeting_system_audio_recovered', 'meeting_summary_generated')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY analytics_source, platform_family, app_version, backend\n"
                "ORDER BY started DESC, completed DESC\n"
                "LIMIT 60"
            ),
        },
        {
            "name": "Desktop Memos & Privacy-Safe Feature Adoption (30d)",
            "description": (
                "Tracks memo_saved volume and closed-enum ui_feature_used interactions by feature, action, "
                "surface, and platform without capturing any content or queries."
            ),
            "tags": ["founder-growth-os", "desktop", "memos", "adoption", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  if(event = 'memo_saved', 'memo', coalesce(nullIf(toString(properties.feature), ''), '<unknown>')) AS feature,\n"
                "  if(event = 'memo_saved', 'saved', coalesce(nullIf(toString(properties.action), ''), '<unknown>')) AS action,\n"
                "  coalesce(nullIf(toString(properties.surface), ''), 'capture') AS surface,\n"
                "  count() AS uses,\n"
                "  uniq(coalesce(nullIf(toString(properties.install_id), ''), toString(person_id))) AS unique_installs_or_users\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('memo_saved', 'ui_feature_used')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "GROUP BY analytics_source, platform_family, feature, action, surface\n"
                "ORDER BY uses DESC\n"
                "LIMIT 80"
            ),
        },
        {
            "name": "Desktop Cross-Platform Model Readiness & Failures (30d)",
            "description": (
                "Cross-platform model_prepare_started/succeeded/failed success rates, p50/p95 duration_ms, "
                "and top error kinds across macOS and Windows (schema_version=1)."
            ),
            "tags": ["founder-growth-os", "desktop", "model-prepare", "product-truth"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.model_family), '<null>') AS model_family,\n"
                "  coalesce(toString(properties.source), '<null>') AS source,\n"
                "  countIf(event = 'model_prepare_started') AS started,\n"
                "  countIf(event = 'model_prepare_succeeded') AS succeeded,\n"
                "  countIf(event = 'model_prepare_failed') AS failed,\n"
                "  round(100.0 * countIf(event = 'model_prepare_succeeded') / nullIf(countIf(event = 'model_prepare_started'), 0), 1) AS success_rate_pct,\n"
                "  round(quantile(0.5)(if(event = 'model_prepare_succeeded' AND properties.duration_ms IS NOT NULL, toFloatOrNull(toString(properties.duration_ms)), NULL))) AS p50_duration_ms,\n"
                "  round(quantile(0.95)(if(event = 'model_prepare_succeeded' AND properties.duration_ms IS NOT NULL, toFloatOrNull(toString(properties.duration_ms)), NULL))) AS p95_duration_ms,\n"
                "  any(if(event = 'model_prepare_failed', nullIf(toString(properties.error_kind), ''), NULL)) AS sample_error_kind\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('model_prepare_started', 'model_prepare_succeeded', 'model_prepare_failed')\n"
                "  AND properties.analytics_source IN ('resonant_swift', 'resonant_windows')\n"
                f"  AND {PROD_APP_ENV_HOGQL_FILTER}\n"
                "  AND JSONExtractRaw(properties, 'schema_version') IN ('1', 'true', '\"1\"')\n"
                "GROUP BY analytics_source, platform_family, model_family, source\n"
                "ORDER BY started DESC\n"
                "LIMIT 80"
            ),
        },
    ]


def site_insights() -> list[dict[str, Any]]:
    return [
        {
            "name": "Site Active Visitors (DAU / WAU / MAU)",
            "description": "Daily, rolling weekly, and rolling monthly active website visitors on www.onresonant.com over the last 30 days.",
            "tags": ["founder-growth-os", "site", "traffic"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "TrendsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "$pageview", "name": "DAU", "math": "dau"},
                        {"kind": "EventsNode", "event": "$pageview", "name": "WAU", "math": "weekly_active"},
                        {"kind": "EventsNode", "event": "$pageview", "name": "MAU", "math": "monthly_active"},
                    ],
                    "version": 4,
                    "interval": "day",
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Acquisition Funnel — Visit → Download Page → Download (30d)",
            "description": "Ordered 7-day user conversion funnel from website pageview to /download page view to download_clicked.",
            "tags": ["founder-growth-os", "site", "acquisition", "funnel"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "FunnelsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "$pageview", "name": "Site Visit"},
                        {"kind": "EventsNode", "event": "download_page_viewed", "name": "Download Page Viewed"},
                        {"kind": "EventsNode", "event": "download_clicked", "name": "Download Clicked"},
                    ],
                    "version": 2,
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "funnelsFilter": {
                        "layout": "vertical",
                        "funnelVizType": "steps",
                        "funnelOrderType": "ordered",
                        "funnelStepReference": "total",
                        "funnelWindowInterval": 7,
                        "funnelWindowIntervalUnit": "day",
                    },
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Full Funnel — Visit → Download → Auth → Signup → Checkout (30d)",
            "description": "Ordered 14-day end-to-end site funnel from landing pageview through download, auth start, signup completion, and checkout start.",
            "tags": ["founder-growth-os", "site", "funnel"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "FunnelsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "$pageview", "name": "Site Visit"},
                        {"kind": "EventsNode", "event": "download_clicked", "name": "Download Clicked"},
                        {"kind": "EventsNode", "event": "auth_started", "name": "Auth Started"},
                        {"kind": "EventsNode", "event": "signup_completed", "name": "Signup Completed"},
                        {"kind": "EventsNode", "event": "checkout_started", "name": "Checkout Started"},
                    ],
                    "version": 2,
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "funnelsFilter": {
                        "layout": "vertical",
                        "funnelVizType": "steps",
                        "funnelOrderType": "ordered",
                        "funnelStepReference": "total",
                        "funnelWindowInterval": 14,
                        "funnelWindowIntervalUnit": "day",
                    },
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Daily Downloads & Download Page Views (30d)",
            "description": "Daily trend of download_page_viewed users, download_clicked total & unique users, and download_platform_switched.",
            "tags": ["founder-growth-os", "site", "downloads"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "TrendsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "download_page_viewed", "name": "Download Page Viewers", "math": "dau"},
                        {"kind": "EventsNode", "event": "download_clicked", "name": "Download Clicks (Total)", "math": "total"},
                        {"kind": "EventsNode", "event": "download_clicked", "name": "Downloaders (Unique)", "math": "dau"},
                        {"kind": "EventsNode", "event": "download_platform_switched", "name": "Platform Switches", "math": "total"},
                    ],
                    "version": 4,
                    "interval": "day",
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Downloads by Platform, Location & Source Route (30d)",
            "description": "Breakdown of download_clicked events by platform, platform_family, CTA location, source_route, installer_kind, and analytics_source (preserves server-side /dl redirects).",
            "tags": ["founder-growth-os", "site", "downloads"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(toString(properties.platform), '<missing>') AS platform,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.location), '<missing>') AS location,\n"
                "  coalesce(toString(properties.source_route), '<missing>') AS source_route,\n"
                "  coalesce(toString(properties.installer_kind), '<missing>') AS installer_kind,\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  count() AS clicks,\n"
                "  uniq(distinct_id) AS unique_downloaders\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'download_clicked'\n"
                f"  AND {SITE_HOST_HOGQL_FILTER}\n"
                "GROUP BY platform, platform_family, location, source_route, installer_kind, analytics_source\n"
                "ORDER BY clicks DESC\n"
                "LIMIT 50"
            ),
        },
        {
            "name": "Site Acquisition by Referrer & UTM Source (30d)",
            "description": "First-touch attribution quality over 30 days: initial referring domain, UTM source/campaign, and source link mapped to visitors, downloaders, download rate %, and signups.",
            "tags": ["founder-growth-os", "site", "attribution"],
            "query": hogql_table_node(
                "WITH per_user AS (\n"
                "  SELECT\n"
                "    person_id,\n"
                "    coalesce(nullIf(argMin(toString(properties.initial_utm_source), timestamp), ''), nullIf(argMin(toString(properties.`$referring_domain`), timestamp), ''), '$direct') AS source,\n"
                "    coalesce(nullIf(argMin(toString(properties.initial_utm_campaign), timestamp), ''), '-') AS campaign,\n"
                "    coalesce(nullIf(argMin(toString(properties.initial_source_link), timestamp), ''), '-') AS source_link,\n"
                "    max(event = '$pageview') AS visited,\n"
                "    max(event = 'download_clicked') AS downloaded,\n"
                "    max(event = 'signup_completed') AS signed_up\n"
                "  FROM events\n"
                "  WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "    AND event IN ('$pageview', 'marketing_landing_viewed', 'download_clicked', 'signup_completed')\n"
                f"    AND {SITE_HOST_HOGQL_FILTER}\n"
                "  GROUP BY person_id\n"
                ")\n"
                "SELECT\n"
                "  source,\n"
                "  campaign,\n"
                "  source_link,\n"
                "  countIf(visited = 1) AS visitors,\n"
                "  countIf(downloaded = 1) AS downloaders,\n"
                "  round(100.0 * countIf(downloaded = 1) / nullIf(countIf(visited = 1), 0), 1) AS download_rate_pct,\n"
                "  countIf(signed_up = 1) AS signups\n"
                "FROM per_user\n"
                "GROUP BY source, campaign, source_link\n"
                "ORDER BY visitors DESC, downloaders DESC\n"
                "LIMIT 30"
            ),
        },
        {
            "name": "Site Top Landing Pages — Visitors & Download Conversion (30d)",
            "description": "First page visited per user in the last 30 days paired with subsequent download conversion rate.",
            "tags": ["founder-growth-os", "site", "acquisition"],
            "query": hogql_table_node(
                "WITH user_landing AS (\n"
                "  SELECT\n"
                "    person_id,\n"
                "    argMinIf(coalesce(toString(properties.`$pathname`), '/'), timestamp, event = '$pageview') AS landing_path,\n"
                "    countIf(event = '$pageview') AS pageviews,\n"
                "    max(event = 'download_clicked') AS downloaded\n"
                "  FROM events\n"
                "  WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "    AND event IN ('$pageview', 'download_clicked')\n"
                f"    AND {SITE_HOST_HOGQL_FILTER}\n"
                "  GROUP BY person_id\n"
                "  HAVING pageviews > 0\n"
                ")\n"
                "SELECT\n"
                "  landing_path,\n"
                "  count() AS visitors,\n"
                "  sum(pageviews) AS total_pageviews,\n"
                "  countIf(downloaded = 1) AS downloaders,\n"
                "  round(100.0 * countIf(downloaded = 1) / nullIf(count(), 0), 1) AS download_conversion_pct\n"
                "FROM user_landing\n"
                "GROUP BY landing_path\n"
                "ORDER BY visitors DESC\n"
                "LIMIT 30"
            ),
        },
        {
            "name": "Site Marketing Landing Views by Source & Path (30d)",
            "description": "Campaign and external-referrer landings captured by MarketingAttributionCapture.",
            "tags": ["founder-growth-os", "site", "attribution"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(nullIf(toString(properties.utm_source), ''), '<none>') AS utm_source,\n"
                "  coalesce(nullIf(toString(properties.source_link), ''), '<none>') AS source_link,\n"
                "  coalesce(nullIf(toString(properties.landing_path), ''), '<none>') AS landing_path,\n"
                "  if(JSONExtractRaw(properties, 'is_social_landing') IN ('true', '1', '\"true\"'), 'true', 'false') AS is_social_landing,\n"
                "  count() AS views,\n"
                "  uniq(distinct_id) AS unique_visitors\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event = 'marketing_landing_viewed'\n"
                f"  AND {SITE_HOST_HOGQL_FILTER}\n"
                "GROUP BY utm_source, source_link, landing_path, is_social_landing\n"
                "ORDER BY views DESC\n"
                "LIMIT 40"
            ),
        },
        {
            "name": "Site Auth & Signup Funnel (30d)",
            "description": "7-day conversion funnel from starting authentication to completing signup.",
            "tags": ["founder-growth-os", "site", "auth", "funnel"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "FunnelsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "auth_started", "name": "Auth Started"},
                        {"kind": "EventsNode", "event": "signup_completed", "name": "Signup Completed"},
                    ],
                    "version": 2,
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "funnelsFilter": {
                        "layout": "vertical",
                        "funnelVizType": "steps",
                        "funnelOrderType": "ordered",
                        "funnelStepReference": "total",
                        "funnelWindowInterval": 7,
                        "funnelWindowIntervalUnit": "day",
                    },
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Pricing & Checkout Funnel (30d)",
            "description": "7-day conversion funnel from pricing plan selection through checkout_started, server checkout_session_created, and checkout_success.",
            "tags": ["founder-growth-os", "site", "monetization", "funnel"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "FunnelsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "pricing_plan_selected", "name": "Plan Selected"},
                        {"kind": "EventsNode", "event": "checkout_started", "name": "Checkout Started"},
                        {"kind": "EventsNode", "event": "checkout_session_created", "name": "Checkout Session Created"},
                        {"kind": "EventsNode", "event": "checkout_success", "name": "Checkout Success"},
                    ],
                    "version": 2,
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "funnelsFilter": {
                        "layout": "vertical",
                        "funnelVizType": "steps",
                        "funnelOrderType": "ordered",
                        "funnelStepReference": "total",
                        "funnelWindowInterval": 7,
                        "funnelWindowIntervalUnit": "day",
                    },
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Monetization & Billing Activity (30d)",
            "description": "Daily trend of pricing selections, billing toggles, checkout starts, checkout sessions, checkout successes, and billing portal opens.",
            "tags": ["founder-growth-os", "site", "monetization"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "TrendsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "pricing_plan_selected", "name": "Pricing Plan Selected", "math": "total"},
                        {"kind": "EventsNode", "event": "billing_interval_changed", "name": "Billing Interval Changed", "math": "total"},
                        {"kind": "EventsNode", "event": "checkout_started", "name": "Checkout Started", "math": "total"},
                        {"kind": "EventsNode", "event": "checkout_session_created", "name": "Checkout Session Created", "math": "total"},
                        {"kind": "EventsNode", "event": "checkout_success", "name": "Checkout Success", "math": "total"},
                        {"kind": "EventsNode", "event": "portal_opened", "name": "Billing Portal Opened", "math": "total"},
                    ],
                    "version": 4,
                    "interval": "day",
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Site Referral, Invite & Setup Loops (30d)",
            "description": "Growth loops and account onboarding engagement over the last 30 days.",
            "tags": ["founder-growth-os", "site", "growth"],
            "query": {
                "kind": "InsightVizNode",
                "source": {
                    "kind": "TrendsQuery",
                    "series": [
                        {"kind": "EventsNode", "event": "invite_link_copied", "name": "Invite Link Copied", "math": "total"},
                        {"kind": "EventsNode", "event": "referral_source_submitted", "name": "Referral Source Submitted", "math": "total"},
                        {"kind": "EventsNode", "event": "dashboard_setup_step_completed", "name": "Setup Step Completed", "math": "total"},
                        {"kind": "EventsNode", "event": "shared_recap_cta_clicked", "name": "Shared Recap CTA Clicked", "math": "total"},
                    ],
                    "version": 4,
                    "interval": "day",
                    "dateRange": {"date_from": "-30d", "explicitDate": False},
                    "filterTestAccounts": True,
                },
            },
        },
        {
            "name": "Phase 0 - Site Source & Data Hygiene Health (30d)",
            "description": "Monitors event volume by analytics_source, platform_family, $host, and PostHog SDK so preview deployments and missing-source tags remain visible.",
            "tags": ["founder-growth-os", "site", "phase-0", "source-health"],
            "query": hogql_table_node(
                "SELECT\n"
                "  event,\n"
                "  coalesce(toString(properties.analytics_source), '<missing>') AS analytics_source,\n"
                "  coalesce(toString(properties.platform_family), '<missing>') AS platform_family,\n"
                "  coalesce(toString(properties.`$host`), '<null>') AS host,\n"
                "  coalesce(toString(properties.`$lib`), '<missing>') AS sdk,\n"
                "  coalesce(toString(properties.`$lib_version`), '<missing>') AS sdk_version,\n"
                "  count() AS events,\n"
                "  uniq(distinct_id) AS unique_users,\n"
                "  max(timestamp) AS last_seen\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "GROUP BY event, analytics_source, platform_family, host, sdk, sdk_version\n"
                "ORDER BY events DESC\n"
                "LIMIT 60"
            ),
        },
        {
            "name": "Site Web Quality — Exceptions, Rageclicks & Web Vitals (30d)",
            "description": "Production website stability and Core Web Vitals summary (LCP, INP, CLS p75 plus exception and rageclick counts).",
            "tags": ["founder-growth-os", "site", "quality"],
            "query": hogql_table_node(
                "SELECT\n"
                "  countIf(event = '$exception') AS exception_events,\n"
                "  uniqIf(distinct_id, event = '$exception') AS users_with_exceptions,\n"
                "  countIf(event = '$rageclick') AS rageclick_events,\n"
                "  uniqIf(distinct_id, event = '$rageclick') AS users_with_rageclicks,\n"
                "  countIf(event = '$web_vitals') AS web_vital_samples,\n"
                "  round(quantileIf(0.75)(toFloatOrNull(toString(properties.`$web_vitals_LCP_value`)), event = '$web_vitals' AND properties.`$web_vitals_LCP_value` IS NOT NULL), 1) AS p75_lcp_ms,\n"
                "  round(quantileIf(0.75)(toFloatOrNull(toString(properties.`$web_vitals_INP_value`)), event = '$web_vitals' AND properties.`$web_vitals_INP_value` IS NOT NULL), 1) AS p75_inp_ms,\n"
                "  round(quantileIf(0.75)(toFloatOrNull(toString(properties.`$web_vitals_CLS_value`)), event = '$web_vitals' AND properties.`$web_vitals_CLS_value` IS NOT NULL), 4) AS p75_cls\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('$exception', '$rageclick', '$web_vitals')\n"
                f"  AND {SITE_HOST_HOGQL_FILTER}"
            ),
        },
        {
            "name": "Site Page Engagement — Scroll Depth, Clicks, Dead & Rage Clicks (30d)",
            "description": "Per-page visitors, autocaptured clicks, rageclicks, dead clicks, and average scroll depth over the last 30 days.",
            "tags": ["founder-growth-os", "site", "quality", "heatmaps"],
            "query": hogql_table_node(
                "SELECT\n"
                "  coalesce(nullIf(toString(properties.`$pathname`), ''), '/') AS pathname,\n"
                "  uniqIf(distinct_id, event = '$pageview') AS visitors,\n"
                "  countIf(event = '$autocapture') AS clicks,\n"
                "  countIf(event = '$rageclick') AS rageclicks,\n"
                "  countIf(event = '$dead_click') AS dead_clicks,\n"
                "  round(avgIf(toFloatOrNull(toString(properties.`$prev_pageview_max_scroll_percentage`)), event = '$pageleave' AND properties.`$prev_pageview_max_scroll_percentage` IS NOT NULL) * 100, 1) AS avg_scroll_pct\n"
                "FROM events\n"
                "WHERE timestamp >= now() - INTERVAL 30 DAY\n"
                "  AND event IN ('$pageview', '$pageleave', '$autocapture', '$rageclick', '$dead_click')\n"
                f"  AND {SITE_HOST_HOGQL_FILTER}\n"
                "GROUP BY pathname\n"
                "ORDER BY visitors DESC\n"
                "LIMIT 20"
            ),
        },
    ]


def app_actions() -> list[dict[str, Any]]:
    return [
        {
            "name": "Swift App Launched",
            "description": "macOS Swift app launch events (analytics_source = resonant_swift).",
            "steps": [
                {
                    "event": "app_launched",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_swift"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Swift First Dictation",
            "description": "First successful dictation milestone in Resonant Swift.",
            "steps": [
                {
                    "event": "first_dictation_completed",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_swift"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Swift Dictation Completed",
            "description": "Completed dictations emitted by Resonant Swift.",
            "steps": [
                {
                    "event": "dictation_completed",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_swift"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Swift Daily Active",
            "description": "Daily active heartbeat emitted by Resonant Swift.",
            "steps": [
                {
                    "event": "daily_active",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_swift"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Swift Monetization Intent",
            "description": "Paywall view, Pro upgrade prompt, checkout start, or trial start in Resonant Swift.",
            "steps": [
                {
                    "event": ev,
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_swift"],
                            "operator": "exact",
                        }
                    ],
                }
                for ev in ["paywall_viewed", "premium_upgrade_prompted", "checkout_started", "trial_started"]
            ],
        },
        {
            "name": "Windows App Launched",
            "description": "Windows app launch events (analytics_source = resonant_windows).",
            "steps": [
                {
                    "event": "app_launched",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_windows"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Windows First Dictation",
            "description": "First successful dictation milestone in Resonant Windows.",
            "steps": [
                {
                    "event": "first_dictation_completed",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_windows"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Windows Dictation Completed",
            "description": "Completed dictations emitted by Resonant Windows.",
            "steps": [
                {
                    "event": "dictation_completed",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_windows"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
        {
            "name": "Windows Daily Active",
            "description": "Daily active heartbeat emitted by Resonant Windows.",
            "steps": [
                {
                    "event": "daily_active",
                    "properties": [
                        {
                            "key": "analytics_source",
                            "type": "event",
                            "value": ["resonant_windows"],
                            "operator": "exact",
                        }
                    ],
                }
            ],
        },
    ]


def app_cohorts() -> list[dict[str, Any]]:
    return [
        {
            "name": "Swift Activated Users",
            "description": "Users who completed at least one dictation_completed event from Resonant Swift in the last 90 days.",
            "filters": {
                "properties": {
                    "type": "AND",
                    "values": [
                        {
                            "type": "behavioral",
                            "key": "dictation_completed",
                            "value": "performed_event",
                            "event_type": "events",
                            "time_value": 90,
                            "time_interval": "day",
                            "event_filters": [
                                {
                                    "key": "analytics_source",
                                    "type": "event",
                                    "value": ["resonant_swift"],
                                    "operator": "exact",
                                }
                            ],
                        }
                    ],
                }
            },
        },
        {
            "name": "Desktop Activated Users (macOS + Windows)",
            "description": "Users who completed at least one dictation_completed event from macOS or Windows in the last 90 days.",
            "filters": {
                "properties": {
                    "type": "AND",
                    "values": [
                        {
                            "type": "behavioral",
                            "key": "dictation_completed",
                            "value": "performed_event",
                            "event_type": "events",
                            "time_value": 90,
                            "time_interval": "day",
                            "event_filters": [
                                {
                                    "key": "analytics_source",
                                    "type": "event",
                                    "value": ["resonant_swift", "resonant_windows"],
                                    "operator": "exact",
                                }
                            ],
                        }
                    ],
                }
            },
        },
        {
            "name": "Swift Identified Users",
            "description": "Persons with an email property set via account sign-in.",
            "filters": {
                "properties": {
                    "type": "AND",
                    "values": [
                        {
                            "key": "email",
                            "type": "person",
                            "operator": "is_set",
                        }
                    ],
                }
            },
        },
    ]


def site_actions() -> list[dict[str, Any]]:
    return [
        {
            "name": "Site Download Clicked",
            "description": "Any desktop or /dl redirect download click on Resonant-Site.",
            "steps": [{"event": "download_clicked"}],
        },
        {
            "name": "Site Signup Completed",
            "description": "User completes account signup on Resonant-Site.",
            "steps": [{"event": "signup_completed"}],
        },
        {
            "name": "Site Checkout Started",
            "description": "User clicks to begin Pro checkout on Resonant-Site.",
            "steps": [{"event": "checkout_started"}],
        },
        {
            "name": "Site Checkout Completed",
            "description": "Polar checkout success or confirmed purchase event.",
            "steps": [{"event": "checkout_success"}, {"event": "checkout_confirmed"}],
        },
    ]


def extract_query_for_api(query_node: dict[str, Any]) -> dict[str, Any]:
    if query_node.get("kind") == "DataVisualizationNode":
        return query_node["source"]
    if query_node.get("kind") == "InsightVizNode":
        return query_node["source"]
    return query_node


def summarize_query_response(resp: dict[str, Any]) -> dict[str, Any]:
    results = resp.get("results")
    if not isinstance(results, list):
        return {"rows_or_series": 0, "sample": list(resp.keys())}

    sample: Any = None
    if results:
        first = results[0]
        if isinstance(first, dict):
            # Trends / Funnels return dicts or list-of-dicts
            sample = [
                {
                    k: r.get(k)
                    for k in ("label", "name", "count", "aggregated_value", "action_id")
                    if k in r
                }
                for r in results[:4]
                if isinstance(r, dict)
            ]
        else:
            sample = first
    return {"rows_or_series": len(results), "sample": sample}


def verify_queries() -> int:
    failures: list[str] = []
    report: dict[str, list[dict[str, Any]]] = {
        "app_126178": [],
        "app_126178_product_health": [],
        "site_123161": [],
    }

    for item in app_fixed_insights():
        payload = {"query": extract_query_for_api(item["query"])}
        try:
            resp = api_request("POST", f"/api/projects/{APP_PROJECT_ID}/query/", payload)
            err = resp.get("error")
            if err:
                raise RuntimeError(str(err))
            results = resp.get("results") or []
            if len(results) == 0:
                raise RuntimeError("expected non-empty results, got 0 rows")
            if "Vocab Boost" in item["name"] and results[0][0] <= 0:
                raise RuntimeError(f"expected events > 0 for Vocab Boost, got {results[0]}")
            summary = summarize_query_response(resp)
            report["app_126178"].append({"id": item["id"], "name": item["name"], "status": "ok", **summary})
        except Exception as exc:
            failures.append(f"126178/{item['id']} ({item['name']}): {exc}")
            report["app_126178"].append({"id": item["id"], "name": item["name"], "status": "error", "error": str(exc)})

    for item in app_product_health_insights():
        payload = {"query": extract_query_for_api(item["query"])}
        try:
            resp = api_request("POST", f"/api/projects/{APP_PROJECT_ID}/query/", payload)
            err = resp.get("error")
            if err:
                raise RuntimeError(str(err))
            summary = summarize_query_response(resp)
            report["app_126178_product_health"].append({"name": item["name"], "status": "ok", **summary})
        except Exception as exc:
            failures.append(f"126178 ({item['name']}): {exc}")
            report["app_126178_product_health"].append({"name": item["name"], "status": "error", "error": str(exc)})

    for item in site_insights():
        payload = {"query": extract_query_for_api(item["query"])}
        try:
            resp = api_request("POST", f"/api/projects/{SITE_PROJECT_ID}/query/", payload)
            err = resp.get("error")
            if err:
                raise RuntimeError(str(err))
            results = resp.get("results") or []
            if len(results) == 0:
                raise RuntimeError("expected non-empty results, got 0 rows")
            summary = summarize_query_response(resp)
            report["site_123161"].append({"name": item["name"], "status": "ok", **summary})
        except Exception as exc:
            failures.append(f"123161 ({item['name']}): {exc}")
            report["site_123161"].append({"name": item["name"], "status": "error", "error": str(exc)})

    print(json.dumps(report, indent=2))
    if failures:
        print("\nFailures:\n- " + "\n- ".join(failures), file=sys.stderr)
        return 1
    return 0


def upsert_actions(project_id: int, desired: list[dict[str, Any]]) -> list[dict[str, Any]]:
    existing = api_request("GET", f"/api/projects/{project_id}/actions/?limit=200").get("results", [])
    by_name = {item["name"]: item for item in existing if item.get("name")}
    results = []
    for spec in desired:
        match = by_name.get(spec["name"])
        if match:
            res = api_request("PATCH", f"/api/projects/{project_id}/actions/{match['id']}/", spec)
            action = "updated"
        else:
            res = api_request("POST", f"/api/projects/{project_id}/actions/", spec)
            action = "created"
        results.append({"id": res["id"], "name": res["name"], "action": action})
    return results


def upsert_cohorts(project_id: int, desired: list[dict[str, Any]]) -> list[dict[str, Any]]:
    existing = api_request("GET", f"/api/projects/{project_id}/cohorts/?limit=200").get("results", [])
    by_name = {item["name"]: item for item in existing if item.get("name")}
    results = []
    for spec in desired:
        match = by_name.get(spec["name"])
        if match:
            res = api_request("PATCH", f"/api/projects/{project_id}/cohorts/{match['id']}/", spec)
            action = "updated"
        else:
            res = api_request("POST", f"/api/projects/{project_id}/cohorts/", spec)
            action = "created"
        results.append({"id": res["id"], "name": res["name"], "action": action})
    return results


def dismiss_active_health_issues(project_id: int, allowed_kinds: set[str]) -> list[str]:
    issues = api_request("GET", f"/api/projects/{project_id}/health_issues/?limit=100").get("results", [])
    dismissed_ids = []
    for issue in issues:
        if issue.get("status") == "active" and not issue.get("dismissed") and issue.get("kind") in allowed_kinds:
            api_request(
                "PATCH",
                f"/api/projects/{project_id}/health_issues/{issue['id']}/",
                {"dismissed": True},
            )
            dismissed_ids.append(issue["id"])
    return dismissed_ids


def find_or_create_dashboard(project_id: int, name: str, description: str, pinned: bool = True) -> tuple[int, str]:
    dashboards = api_request("GET", f"/api/projects/{project_id}/dashboards/?limit=200").get("results", [])
    for dash in dashboards:
        if not dash.get("deleted") and dash.get("name") == name:
            api_request(
                "PATCH",
                f"/api/projects/{project_id}/dashboards/{dash['id']}/",
                {"description": description, "pinned": pinned},
            )
            return int(dash["id"]), "updated"
    created = api_request(
        "POST",
        f"/api/projects/{project_id}/dashboards/",
        {"name": name, "description": description, "pinned": pinned},
    )
    return int(created["id"]), "created"


def upsert_dashboard_insights(
    project_id: int,
    dashboard_id: int,
    specs: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    existing_insights = api_request(
        "GET",
        f"/api/projects/{project_id}/insights/?limit=200",
    ).get("results", [])
    by_name = {
        ins["name"]: ins
        for ins in existing_insights
        if not ins.get("deleted") and ins.get("name")
    }

    results = []
    for spec in specs:
        payload = {
            "name": spec["name"],
            "description": spec["description"],
            "tags": spec["tags"],
            "query": spec["query"],
            "saved": True,
            "dashboards": [dashboard_id],
        }
        match = by_name.get(spec["name"])
        if match:
            saved = api_request(
                "PATCH",
                f"/api/projects/{project_id}/insights/{match['id']}/",
                payload,
            )
            op = "updated"
        else:
            saved = api_request("POST", f"/api/projects/{project_id}/insights/", payload)
            op = "created"

        refreshed = api_request(
            "GET",
            f"/api/projects/{project_id}/insights/{saved['id']}/?refresh=blocking",
        )
        results.append({
            "id": refreshed["id"],
            "name": refreshed["name"],
            "action": op,
            "saved": refreshed.get("saved"),
            "has_result": bool(refreshed.get("result")),
        })
    return results


def app_project_settings_payload() -> dict[str, Any]:
    return {
        "completed_snippet_onboarding": True,
        "has_completed_onboarding_for": {
            "session_replay": True,
            "product_analytics": True,
            "feature_flags": True,
            "experiments": True,
            "error_tracking": True,
        },
        "primary_dashboard": FOUNDER_GROWTH_OS_DASHBOARD_ID,
        "home_tab_dashboard": FOUNDER_GROWTH_OS_DASHBOARD_ID,
        "app_urls": ["https://www.onresonant.com"],
        "autocapture_web_vitals_opt_in": False,
        "session_recording_opt_in": False,
        "heatmaps_opt_in": False,
        "capture_console_log_opt_in": False,
        "session_recording_masking_config": {"maskAllInputs": True},
        "customer_analytics_config": {
            "activity_event": {"kind": "EventsNode", "name": "daily_active", "event": "daily_active"},
            "signup_pageview_event": {},
            "signup_event": {"kind": "EventsNode", "name": "auth_signed_in", "event": "auth_signed_in"},
            "subscription_event": {"kind": "EventsNode", "name": "trial_started", "event": "trial_started"},
            "payment_event": {
                "kind": "EventsNode",
                "name": "subscription_sync_succeeded",
                "event": "subscription_sync_succeeded",
            },
        },
    }


def apply_all() -> int:
    # 1. Resonant-App (126178) project settings
    app_project = api_request(
        "PATCH",
        f"/api/projects/{APP_PROJECT_ID}/",
        app_project_settings_payload(),
    )

    app_dismissed = dismiss_active_health_issues(
        APP_PROJECT_ID,
        {"sdk_outdated", "web_vitals", "authorized_urls"},
    )

    # Rename duplicate lifetime words insight
    api_request(
        "PATCH",
        f"/api/projects/{APP_PROJECT_ID}/insights/{LIFETIME_WORDS_INSIGHT_ID}/",
        {"name": "Swift total words (lifetime counter)"},
    )

    # Fix all 10 broken Founder Growth OS tiles and refresh
    app_fixed_results = []
    for item in app_fixed_insights():
        patched = api_request(
            "PATCH",
            f"/api/projects/{APP_PROJECT_ID}/insights/{item['id']}/",
            {
                "name": item["name"],
                "description": item["description"],
                "tags": item["tags"],
                "query": item["query"],
                "saved": True,
                "dashboards": [FOUNDER_GROWTH_OS_DASHBOARD_ID],
            },
        )
        refreshed = api_request(
            "GET",
            f"/api/projects/{APP_PROJECT_ID}/insights/{patched['id']}/?refresh=blocking",
        )
        app_fixed_results.append({
            "id": refreshed["id"],
            "name": refreshed["name"],
            "saved": refreshed.get("saved"),
            "has_result": bool(refreshed.get("result")),
        })

    app_product_health_results = upsert_dashboard_insights(
        APP_PROJECT_ID,
        FOUNDER_GROWTH_OS_DASHBOARD_ID,
        app_product_health_insights(),
    )

    app_action_results = upsert_actions(APP_PROJECT_ID, app_actions())
    app_cohort_results = upsert_cohorts(APP_PROJECT_ID, app_cohorts())

    # 2. Resonant-Site (123161) dashboard, settings, actions, health, and 14 saved insights
    site_dash_id, site_dash_action = find_or_create_dashboard(
        SITE_PROJECT_ID,
        SITE_DASHBOARD_NAME,
        (
            "Unified acquisition, download, signup, checkout, attribution, and web quality "
            "operating dashboard for www.onresonant.com. Mirrors Resonant-App's Founder Growth OS."
        ),
        pinned=True,
    )
    api_request(
        "PATCH",
        f"/api/projects/{SITE_PROJECT_ID}/dashboards/{SITE_DEFAULT_DASHBOARD_ID}/",
        {"pinned": False},
    )

    site_project = api_request(
        "PATCH",
        f"/api/projects/{SITE_PROJECT_ID}/",
        {
            "completed_snippet_onboarding": True,
            "has_completed_onboarding_for": {
                "product_analytics": True,
                "web_analytics": True,
                "session_replay": True,
                "error_tracking": True,
                "feature_flags": True,
                "experiments": True,
            },
            "primary_dashboard": site_dash_id,
            "home_tab_dashboard": site_dash_id,
            "app_urls": ["https://www.onresonant.com", "https://onresonant.com"],
            "heatmaps_opt_in": True,
            "capture_dead_clicks": True,
            "autocapture_exceptions_opt_in": True,
            "capture_console_log_opt_in": False,
            "session_recording_opt_in": True,
            "session_recording_masking_config": {
                "maskAllInputs": True,
                "maskTextSelector": ".ph-mask, [data-ph-mask], textarea, [contenteditable]",
            },
            "session_recording_network_payload_capture_config": {
                "recordHeaders": False,
                "recordBody": False,
            },
            "session_recording_url_blocklist_config": [
                {"url": r".*/account/workspace(/|$|\?)", "matching": "regex"},
                {"url": r".*/account/shared-recaps(/|$|\?)", "matching": "regex"},
                {"url": r".*/recap/.*", "matching": "regex"},
                {"url": r".*/account/support(/|$|\?)", "matching": "regex"},
                {"url": r".*/dictate(/|$|\?)", "matching": "regex"},
                {"url": r".*/vault(/|$|\?)", "matching": "regex"},
            ],
            "test_account_filters": [
                {
                    "key": "$host",
                    "type": "event",
                    "value": "^(localhost|127\\.0\\.0\\.1)($|:)",
                    "operator": "not_regex",
                },
                {
                    "key": "$host",
                    "type": "event",
                    "value": "\\.workers\\.dev$",
                    "operator": "not_regex",
                },
            ],
            "test_account_filters_default_checked": True,
            "customer_analytics_config": {
                "activity_event": {"kind": "EventsNode", "name": "$pageview", "event": "$pageview"},
                "signup_pageview_event": {},
                "signup_event": {"kind": "EventsNode", "name": "signup_completed", "event": "signup_completed"},
                "subscription_event": {"kind": "EventsNode", "name": "checkout_success", "event": "checkout_success"},
                "payment_event": {"kind": "EventsNode", "name": "checkout_confirmed", "event": "checkout_confirmed"},
            },
        },
    )

    site_dismissed = dismiss_active_health_issues(SITE_PROJECT_ID, {"sdk_outdated"})
    site_action_results = upsert_actions(SITE_PROJECT_ID, site_actions())

    site_insight_results = upsert_dashboard_insights(
        SITE_PROJECT_ID,
        site_dash_id,
        site_insights(),
    )

    print(json.dumps({
        "app_project": {
            "id": APP_PROJECT_ID,
            "primary_dashboard": app_project.get("primary_dashboard"),
            "has_completed_onboarding_for": app_project.get("has_completed_onboarding_for"),
            "dismissed_health_issues": app_dismissed,
            "fixed_insights": app_fixed_results,
            "product_health_insights": app_product_health_results,
            "actions": app_action_results,
            "cohorts": app_cohort_results,
        },
        "site_project": {
            "id": SITE_PROJECT_ID,
            "dashboard": {"id": site_dash_id, "name": SITE_DASHBOARD_NAME, "action": site_dash_action},
            "primary_dashboard": site_project.get("primary_dashboard"),
            "has_completed_onboarding_for": site_project.get("has_completed_onboarding_for"),
            "dismissed_health_issues": site_dismissed,
            "actions": site_action_results,
            "insights": site_insight_results,
        },
    }, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument(
        "--verify-queries",
        action="store_true",
        help="Execute all 24 query definitions against live PostHog EU data without mutating state.",
    )
    mode.add_argument(
        "--apply",
        action="store_true",
        help="Idempotently apply all settings, dashboards, insights, actions, cohorts, and health dismissals.",
    )
    args = parser.parse_args()
    if args.verify_queries:
        return verify_queries()
    return apply_all()


if __name__ == "__main__":
    raise SystemExit(main())
