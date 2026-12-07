"""Tests for ops/neon_usage.py. Run: python3 -I -m unittest discover -s ops"""

import unittest
from datetime import datetime, timezone

from neon_usage import evaluate, latest_snapshot, render_comment

DEC = {"consumption_period_start": "2026-12-01T00:00:00Z",
       "consumption_period_end": "2027-01-01T00:00:00Z"}
LIMITS = {"cap": 100.0, "rate_limit": 3.2, "used_alert": 80.0}


def project(cu_h, period=DEC):
    return {"compute_time_seconds": cu_h * 3600, **period}


def at(day, hour=0):
    return datetime(2026, 12, day, hour, tzinfo=timezone.utc)


def snap(when, cu_h, period_start="2026-12-01T00:00:00Z"):
    return {"at": when.strftime("%Y-%m-%dT%H:%M:%SZ"), "cu_h": cu_h, "period_start": period_start}


class EvaluateTest(unittest.TestCase):
    def test_rate_over_24h(self):
        r = evaluate(project(24.0), snap(at(8), 21.0), at(9), **LIMITS)
        self.assertAlmostEqual(r["rate_per_day"], 3.0)
        self.assertFalse(r["alert"])

    def test_late_cron_is_normalised_by_elapsed_hours(self):
        # 26 h between runs, 6.5 CU-h burned -> 6.0/day, not 6.5.
        r = evaluate(project(27.5), snap(at(8), 21.0), at(9, 2), **LIMITS)
        self.assertAlmostEqual(r["rate_per_day"], 6.0)
        self.assertTrue(r["alert"])
        self.assertIn("burn 6.00/day", r["reasons"][0])

    def test_pinned_awake_projects_over_cap(self):
        r = evaluate(project(27.0), snap(at(8), 21.0), at(9), **LIMITS)
        self.assertGreater(r["projected"], 100)
        self.assertTrue(any("projected" in x for x in r["reasons"]))

    def test_period_reset_uses_period_start(self):
        jan = {"consumption_period_start": "2027-01-01T00:00:00Z",
               "consumption_period_end": "2027-02-01T00:00:00Z"}
        now = datetime(2027, 1, 2, tzinfo=timezone.utc)
        r = evaluate(project(3.0, jan), snap(at(31), 95.0), now, **LIMITS)
        self.assertAlmostEqual(r["rate_per_day"], 3.0)
        self.assertFalse(r["alert"])

    def test_no_previous_snapshot_uses_period_start(self):
        r = evaluate(project(21.0), None, at(8), **LIMITS)
        self.assertAlmostEqual(r["rate_per_day"], 3.0)
        self.assertAlmostEqual(r["avg_per_day"], 3.0)

    def test_too_recent_snapshot_has_no_rate(self):
        r = evaluate(project(21.1), snap(at(8), 21.0), at(8).replace(minute=30), **LIMITS)
        self.assertIsNone(r["rate_per_day"])

    def test_used_alert(self):
        r = evaluate(project(80.0), None, at(28), **LIMITS)
        self.assertTrue(any("alert level" in x for x in r["reasons"]))

    def test_break_even(self):
        r = evaluate(project(21.0), None, at(8), **LIMITS)
        self.assertAlmostEqual(r["break_even_per_day"], 79.0 / 24)


class SnapshotRoundTripTest(unittest.TestCase):
    def test_comment_marker_round_trips(self):
        r = evaluate(project(24.0), snap(at(8), 21.0), at(9), **LIMITS)
        prev = latest_snapshot(["unrelated", render_comment(r), "a human note"])
        self.assertEqual(prev, {"at": "2026-12-09T00:00:00Z", "cu_h": 24.0,
                                "period_start": "2026-12-01T00:00:00Z"})

    def test_no_marker(self):
        self.assertIsNone(latest_snapshot(["hello", ""]))


if __name__ == "__main__":
    unittest.main()
