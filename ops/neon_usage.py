#!/usr/bin/env python3
"""Neon CU-hour monitor: is this month's burn on track for the free cap?

Neon Free allows 100 CU-hours a month, account-wide. Neon bills the wall-clock time the
compute is awake, so a server that never sleeps (Render Starter) can pin it awake. Going
over the cap means Neon refuses connections and the site goes down (lessons.md 2026-09-27).

The script reads the project's consumption from the Neon API and prints:
- the month average
- the rate since the last snapshot, scaled to 24 h
- the break-even rate for the rest of the period
- a month-end projection

Snapshots live as hidden markers in the comments of a tracking issue, so the issue's
comment history is also the daily log. Stdlib only.

    # read-only, local (NEON_API_KEY from .envrc)
    NEON_PROJECT_ID=orange-pine-95532643 python3 -I ops/neon_usage.py --issue N
    # what the daily GitHub Action does
    python3 -I ops/neon_usage.py --issue N --post
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone

NEON_API = "https://console.neon.tech/api/v2"
GITHUB_API = "https://api.github.com"
MARKER_RE = re.compile(r"<!-- neon-usage (\{.*?\}) -->")
# A delta over less than this many hours is too noisy to scale to a day.
MIN_DELTA_HOURS = 1.0


def parse_ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def iso(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def http_json(method: str, url: str, headers: dict, body: dict | None = None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


# --- pure logic -----------------------------------------------------------------------


def latest_snapshot(comment_bodies: list[str]) -> dict | None:
    """The newest snapshot marker in comments listed oldest first, or None."""
    for body in reversed(comment_bodies):
        matches = MARKER_RE.findall(body or "")
        if matches:
            return json.loads(matches[-1])
    return None


def evaluate(project: dict, prev: dict | None, now: datetime, *, cap: float,
             rate_limit: float, used_alert: float) -> dict:
    """Usage figures and alert reasons for one reading of the Neon project."""
    used = project["compute_time_seconds"] / 3600
    start = parse_ts(project["consumption_period_start"])
    end = parse_ts(project["consumption_period_end"])
    elapsed_days = max((now - start).total_seconds() / 86400, 1e-9)
    left_days = max((end - now).total_seconds() / 86400, 0.0)
    avg = used / elapsed_days

    # Rate since the last snapshot. A snapshot from an earlier period (the counter
    # reset on the 1st) is useless, so use the period start, where usage was 0.
    if prev and prev.get("period_start") == iso(start) and prev["cu_h"] <= used:
        base_at, base_cu = parse_ts(prev["at"]), prev["cu_h"]
    else:
        base_at, base_cu = start, 0.0
    delta_hours = (now - base_at).total_seconds() / 3600
    rate = (used - base_cu) / delta_hours * 24 if delta_hours >= MIN_DELTA_HOURS else None

    projected = used + max(avg, rate or 0.0) * left_days
    break_even = (cap - used) / left_days if left_days > 0 else math.inf

    reasons = []
    if rate is not None and rate > rate_limit:
        reasons.append(f"burn {rate:.2f}/day over the last {delta_hours:.1f} h "
                       f"is above {rate_limit:g}/day")
    if projected > cap:
        reasons.append(f"projected month-end {projected:.1f} is above the {cap:g} cap")
    if used >= used_alert:
        reasons.append(f"used {used:.1f} has reached the {used_alert:g} alert level")

    return {
        "at": iso(now),
        "period_start": iso(start),
        "period_end": iso(end),
        "cu_h": round(used, 3),
        "avg_per_day": avg,
        "rate_per_day": rate,
        "delta_hours": delta_hours,
        "left_days": left_days,
        "break_even_per_day": break_even,
        "projected": projected,
        "cap": cap,
        "alert": bool(reasons),
        "reasons": reasons,
    }


def summary_line(r: dict) -> str:
    rate = f"{r['rate_per_day']:.2f}/day over {r['delta_hours']:.1f} h" \
        if r["rate_per_day"] is not None else "n/a (snapshot too recent)"
    return (f"Neon {r['cu_h']:.2f}/{r['cap']:g} CU-h | avg {r['avg_per_day']:.2f}/day | "
            f"recent {rate} | break-even {r['break_even_per_day']:.2f}/day | "
            f"projected {r['projected']:.1f} | {'ALERT' if r['alert'] else 'ok'}")


def render_comment(r: dict) -> str:
    marker = json.dumps({"at": r["at"], "cu_h": r["cu_h"], "period_start": r["period_start"]})
    status = "🚨 **ALERT**: " + "; ".join(r["reasons"]) if r["alert"] else "✅ on track"
    rate = f"{r['rate_per_day']:.2f} over {r['delta_hours']:.1f} h" \
        if r["rate_per_day"] is not None else "n/a"
    return "\n".join([
        f"**{r['at']}**: {status}",
        "",
        "| used | month avg/day | recent/day | break-even/day | projected | days left |",
        "|---|---|---|---|---|---|",
        f"| {r['cu_h']:.2f} / {r['cap']:g} | {r['avg_per_day']:.2f} | {rate} | "
        f"{r['break_even_per_day']:.2f} | {r['projected']:.1f} | {r['left_days']:.1f} |",
        "",
        f"<!-- neon-usage {marker} -->",
    ])


# --- I/O --------------------------------------------------------------------------------


def github_token() -> str | None:
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        return token
    try:
        out = subprocess.run(["gh", "auth", "token"], capture_output=True, text=True, timeout=10)
        return out.stdout.strip() or None
    except (OSError, subprocess.SubprocessError):
        return None


def github_headers(token: str | None) -> dict:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "neon-usage-monitor"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def issue_comment_bodies(repo: str, issue: int, headers: dict) -> list[str]:
    """Bodies of the issue's newest comments (last two pages), oldest first."""
    count = http_json("GET", f"{GITHUB_API}/repos/{repo}/issues/{issue}", headers)["comments"]
    last_page = max(1, math.ceil(count / 100))
    bodies: list[str] = []
    for page in range(max(1, last_page - 1), last_page + 1):
        url = f"{GITHUB_API}/repos/{repo}/issues/{issue}/comments?per_page=100&page={page}"
        bodies += [c["body"] for c in http_json("GET", url, headers)]
    return bodies


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--project", default=os.environ.get("NEON_PROJECT_ID"))
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "tchalcraft/music_studio"))
    ap.add_argument("--issue", type=int, help="tracking issue holding the snapshots")
    ap.add_argument("--post", action="store_true", help="append this snapshot to the issue")
    ap.add_argument("--cap", type=float, default=100.0)
    ap.add_argument("--threshold", type=float, default=3.2, help="alert above this CU-h/day")
    ap.add_argument("--used-alert", type=float, default=80.0)
    args = ap.parse_args(argv)

    key = os.environ.get("NEON_API_KEY")
    if not key or not args.project:
        print("NEON_API_KEY and NEON_PROJECT_ID (or --project) are required", file=sys.stderr)
        return 2
    if args.post and not args.issue:
        print("--post needs --issue", file=sys.stderr)
        return 2

    project = http_json("GET", f"{NEON_API}/projects/{args.project}",
                        {"Authorization": f"Bearer {key}", "Accept": "application/json"})["project"]

    headers = github_headers(github_token())
    prev = latest_snapshot(issue_comment_bodies(args.repo, args.issue, headers)) if args.issue else None

    result = evaluate(project, prev, datetime.now(timezone.utc), cap=args.cap,
                      rate_limit=args.threshold, used_alert=args.used_alert)
    print(summary_line(result))
    for reason in result["reasons"]:
        print(f"  - {reason}")

    if args.post:
        http_json("POST", f"{GITHUB_API}/repos/{args.repo}/issues/{args.issue}/comments",
                  headers, {"body": render_comment(result)})

    if out := os.environ.get("GITHUB_OUTPUT"):
        with open(out, "a") as fh:
            fh.write(f"alert={'true' if result['alert'] else 'false'}\n")
    if step_summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(step_summary, "a") as fh:
            fh.write(render_comment(result) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
