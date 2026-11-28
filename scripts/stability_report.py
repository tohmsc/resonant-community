#!/usr/bin/env python3
"""Crash and hang report for the Swift app (Sentry `resonant/apple-ios` only).

Usage:
  scripts/stability_report.py                  # newest 3 releases
  scripts/stability_report.py --releases 5
  scripts/stability_report.py --local         # also this Mac's last 24 h
  scripts/stability_report.py --local --hours 72 --json

Sections:
  1. Release health: crash-free sessions/users and crashed sessions.
  2. Crash groups (level:fatal) per release.
  3. The largest app-hang groups on the newest release, with their culprit.
  4. --local: main-thread stalls from the unified log and Resonant crash
     reports in DiagnosticReports, each matched to this Mac's Sentry event
     (by install id and time), so a local "mainActorStall=8753ms" line gets
     the issue and the code that caused it.

Needs the `sentry` CLI, logged in (`sentry auth status`). The Electron app's
project (`electron-resonant`) is never queried.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import urllib.parse
from datetime import datetime, timedelta, timezone
from pathlib import Path


ORG = "resonant"
PROJECT = "apple-ios"
BUNDLE_ID = "com.resonance.resonant"
LOG_SUBSYSTEM = "com.resonance.resonant"
MATCH_WINDOW = timedelta(seconds=120)
CRASH_REPORT_DIRS = [
    Path.home() / "Library/Logs/DiagnosticReports",
    Path.home() / "Library/Logs/DiagnosticReports/Retired",
]


def sentry_api(endpoint: str) -> object:
    result = subprocess.run(
        ["sentry", "api", endpoint],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise SystemExit(f"sentry api {endpoint} failed: {result.stderr.strip() or result.stdout.strip()}")
    return json.loads(result.stdout)


def discover(query: str, fields: list[str], period: str, sort: str = "-count()", limit: int = 50) -> list[dict]:
    params = [("field", field) for field in fields]
    params += [
        ("project", PROJECT),
        ("query", query),
        ("statsPeriod", period),
        ("sort", sort),
        ("dataset", "errors"),
        ("per_page", str(limit)),
    ]
    endpoint = f"/api/0/organizations/{ORG}/events/?{urllib.parse.urlencode(params)}"
    return sentry_api(endpoint).get("data", [])


def parse_time(value: str) -> datetime:
    # Sentry: 2026-10-27T15:15:30+00:00 or ...Z
    # Unified log: 2026-10-27 16:15:36.896461+0100
    # Crash report (.ips): 2026-10-27 12:59:43.4458 +0100
    text = value.strip().replace("Z", "+00:00")
    if text[-6:-5] == " " and text[-5] in "+-":
        text = text[:-6] + text[-5:]
    if "T" not in text:
        text = text.replace(" ", "T", 1)
    if len(text) > 5 and text[-5] in "+-" and text[-3] != ":":
        text = text[:-2] + ":" + text[-2:]
    return datetime.fromisoformat(text).astimezone(timezone.utc)


def short_release(release: str) -> str:
    return release.split("@")[-1].split("+")[0]


# MARK: - Release-wide sections

def newest_releases(count: int) -> list[dict]:
    # `sentry release list` attaches session health; the raw releases
    # endpoint only does with extra project scoping.
    result = subprocess.run(
        ["sentry", "release", "list", f"{ORG}/{PROJECT}", "--limit", str(count), "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        raise SystemExit(f"sentry release list failed: {result.stderr.strip() or result.stdout.strip()}")
    releases = json.loads(result.stdout)
    if isinstance(releases, dict):
        releases = releases.get("data", [])
    rows = []
    for release in releases[:count]:
        health = {}
        for project in release.get("projects", []):
            health = project.get("healthData") or health
        rows.append({
            "release": release.get("version", ""),
            "date": (release.get("dateCreated") or "")[:10],
            "crash_free_sessions": health.get("crashFreeSessions"),
            "crash_free_users": health.get("crashFreeUsers"),
            "sessions_crashed": health.get("sessionsCrashed"),
            "total_sessions": health.get("totalSessions"),
            "total_users": health.get("totalUsers"),
        })
    return rows


_issue_cache: dict[str, dict] = {}


def issue_summary(short_id: str) -> dict:
    if short_id not in _issue_cache:
        issue = sentry_api(f"/api/0/organizations/{ORG}/issues/{short_id}/")
        _issue_cache[short_id] = {"title": issue.get("title", ""), "culprit": issue.get("culprit", "")}
    return _issue_cache[short_id]


def grouped_by_issue(query: str, limit: int = 50) -> list[dict]:
    # Grouping only by issue keeps one row per issue; titles of crash events
    # vary by faulting address.
    rows = discover(query, ["issue", "count()", "count_unique(user)"], period="90d", limit=limit)
    for row in rows:
        row.update(issue_summary(row["issue"]))
    return rows


def crash_groups(release: str) -> list[dict]:
    return grouped_by_issue(f'level:fatal release:"{release}"')


def hang_groups(release: str, limit: int) -> list[dict]:
    return grouped_by_issue(f'release:"{release}" title:"App Hanging*"', limit=limit)


# MARK: - Local evidence

def install_id() -> str | None:
    result = subprocess.run(
        ["defaults", "read", BUNDLE_ID, "analyticsInstallId"],
        capture_output=True,
        text=True,
        check=False,
    )
    value = result.stdout.strip()
    return value or None


def local_stalls(hours: int) -> list[dict]:
    predicate = f'subsystem == "{LOG_SUBSYSTEM}" AND category == "main-thread"'
    result = subprocess.run(
        ["/usr/bin/log", "show", "--style", "ndjson", "--last", f"{hours}h", "--predicate", predicate],
        capture_output=True,
        text=True,
        check=False,
    )
    stalls = []
    for line in result.stdout.splitlines():
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        message = entry.get("eventMessage", "")
        if "mainActorStall=" not in message:
            continue
        milliseconds = message.split("mainActorStall=", 1)[1].split("ms", 1)[0]
        stalls.append({
            "time": parse_time(entry["timestamp"]),
            "stall_ms": int(milliseconds) if milliseconds.isdigit() else None,
        })
    return stalls


def local_crash_reports(hours: int) -> list[dict]:
    cutoff = datetime.now(timezone.utc) - timedelta(hours=hours)
    reports = []
    for directory in CRASH_REPORT_DIRS:
        for path in sorted(directory.glob("Resonant-*.ips")):
            try:
                header, body = path.read_text().split("\n", 1)
                meta = json.loads(header)
                detail = json.loads(body)
            except (OSError, ValueError):
                continue
            captured = parse_time(detail.get("captureTime") or meta.get("timestamp", ""))
            if captured < cutoff:
                continue
            exception = detail.get("exception") or {}
            reports.append({
                "time": captured,
                "path": str(path),
                "app_version": meta.get("app_version"),
                "exception": f'{exception.get("type", "?")} ({exception.get("signal", "?")})',
                "codes": exception.get("codes", ""),
            })
    return reports


def own_sentry_events(installation_id: str, hours: int) -> list[dict]:
    rows = discover(
        f"install_id:{installation_id}",
        ["timestamp", "issue", "title", "culprit", "release", "level"],
        period=f"{max(1, hours)}h",
        sort="-timestamp",
        limit=100,
    )
    for row in rows:
        row["time"] = parse_time(row["timestamp"])
    return rows


def nearest_event(moment: datetime, events: list[dict], predicate) -> dict | None:
    candidates = [
        event for event in events
        if predicate(event) and abs(event["time"] - moment) <= MATCH_WINDOW
    ]
    return min(candidates, key=lambda event: abs(event["time"] - moment), default=None)


# MARK: - Output

def percent(value: float | None) -> str:
    return "—" if value is None else f"{value:.2f}%"


def print_report(report: dict) -> None:
    print(f"Sentry {ORG}/{PROJECT} — release health")
    for row in report["releases"]:
        print(
            f"  {short_release(row['release']):<10} {row['date']}  "
            f"crash-free sessions {percent(row['crash_free_sessions']):>8}  "
            f"users {percent(row['crash_free_users']):>8}  "
            f"crashed {row['sessions_crashed'] or 0}/{row['total_sessions'] or 0} sessions"
        )

    for release, groups in report["crashes"].items():
        print(f"\nCrash groups on {short_release(release)}")
        if not groups:
            print("  none")
        for group in groups:
            print(
                f"  {group['issue']:<14} events {group['count()']:>4}  users {group['count_unique(user)']:>3}  "
                f"{group.get('culprit') or ''} — {group.get('title', '')[:70]}"
            )

    newest = report["releases"][0]["release"] if report["releases"] else None
    if newest:
        print(f"\nLargest hang groups on {short_release(newest)}")
        for group in report["hangs"]:
            print(
                f"  {group['issue']:<14} events {group['count()']:>4}  users {group['count_unique(user)']:>3}  "
                f"{group.get('culprit') or ''}"
            )

    local = report.get("local")
    if local is None:
        return
    print(f"\nThis Mac (install id {local['install_id'] or 'unknown'}), last {local['hours']} h")
    if not local["stalls"] and not local["crash_reports"]:
        print("  no main-thread stalls or crash reports")
    for stall in local["stalls"]:
        match = stall.get("sentry")
        culprit = f"{match['issue']} {match.get('culprit') or ''}" if match else "no Sentry hang event within 2 min"
        print(f"  {stall['time'].astimezone():%m-%d %H:%M:%S}  stall {stall['stall_ms']} ms  → {culprit}")
    for crash in local["crash_reports"]:
        match = crash.get("sentry")
        culprit = f"{match['issue']} {match.get('culprit') or ''}" if match else "no Sentry crash event within 2 min"
        print(
            f"  {crash['time'].astimezone():%m-%d %H:%M:%S}  crash {crash['exception']} "
            f"{crash['app_version']}  → {culprit}\n      {crash['path']}"
        )


def to_json(report: dict) -> str:
    def default(value):
        if isinstance(value, datetime):
            return value.isoformat()
        raise TypeError(type(value))
    return json.dumps(report, indent=2, default=default)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--releases", type=int, default=3, help="newest releases to summarize (default 3)")
    parser.add_argument("--hangs", type=int, default=15, help="hang groups to list for the newest release")
    parser.add_argument("--local", action="store_true", help="include this Mac's stalls and crash reports")
    parser.add_argument("--hours", type=int, default=24, help="local look-back window (default 24)")
    parser.add_argument("--json", action="store_true", help="print JSON instead of text")
    args = parser.parse_args()

    releases = newest_releases(args.releases)
    report: dict = {
        "releases": releases,
        "crashes": {row["release"]: crash_groups(row["release"]) for row in releases},
        "hangs": hang_groups(releases[0]["release"], args.hangs) if releases else [],
    }

    if args.local:
        installation_id = install_id()
        events = own_sentry_events(installation_id, args.hours) if installation_id else []
        stalls = local_stalls(args.hours)
        crashes = local_crash_reports(args.hours)
        for stall in stalls:
            stall["sentry"] = nearest_event(
                stall["time"], events, lambda event: event.get("title", "").startswith("App Hanging")
            )
        for crash in crashes:
            crash["sentry"] = nearest_event(
                crash["time"], events, lambda event: event.get("level") == "fatal"
            )
        report["local"] = {
            "install_id": installation_id,
            "hours": args.hours,
            "stalls": stalls,
            "crash_reports": crashes,
        }

    if args.json:
        print(to_json(report))
    else:
        print_report(report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
