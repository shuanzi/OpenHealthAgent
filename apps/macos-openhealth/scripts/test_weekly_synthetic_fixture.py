#!/usr/bin/env python3
"""Check the real loopback fixture's weekly scenarios without touching its normal dist config."""
import base64
import json
import math
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


class WeeklySyntheticFixtureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory(prefix="oha-weekly-fixture-")
        cls.root = Path(cls.temporary.name)
        package = Path(__file__).resolve().parent.parent
        (cls.root / "scripts").mkdir()
        fixtures = cls.root / "Tests/OpenHealthMacTests/Fixtures"
        fixtures.mkdir(parents=True)
        shutil.copyfile(package / "scripts/serve_synthetic_fixture.py", cls.root / "scripts/serve_synthetic_fixture.py")
        shutil.copyfile(package / "Tests/OpenHealthMacTests/Fixtures/wire-v2.json", fixtures / "wire-v2.json")

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def fetch(self, scenario, query=""):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        process = subprocess.Popen([sys.executable, str(self.root / "scripts/serve_synthetic_fixture.py"),
            "--port", str(port), "--weekly-review", "--scenario", scenario],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        token = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
        suffix = "?" + query if query else ""
        request = Request(f"http://127.0.0.1:{port}/local/v2/weekly-review-trends{suffix}",
                          headers={"Authorization": "Bearer " + token})
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                try:
                    with urlopen(request, timeout=0.5) as response:
                        return response.status, json.load(response)
                except HTTPError as error:
                    return error.code, json.load(error)
                except URLError:
                    if process.poll() is not None:
                        self.fail(process.stderr.read().decode())
                    time.sleep(0.02)
            self.fail("Synthetic fixture did not become ready")
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=3)
            process.stderr.close()

    def assert_weekly(self, scenario):
        code, body = self.fetch(scenario)
        self.assertEqual(code, 200)
        self.assertEqual(len(body["metrics"]), 4 if scenario == "weekly_empty" else 5)
        for metric in body["metrics"]:
            points = metric["points"]
            baseline = metric["baseline_4w"]
            observed = sum(point["observed_days"] for point in points[7:11])
            self.assertEqual(baseline["observed_days"], observed)
            status = "hidden" if body["hide_scores_mode"] else "ready" if observed >= 7 else "insufficient_data"
            self.assertEqual(baseline["status"], status)
            if status == "ready":
                weighted = sum(point["value"] * point["observed_days"] for point in points[7:11] if point["value"] is not None) / observed
                self.assertTrue(math.isclose(baseline["value"], weighted))
            else:
                self.assertIsNone(baseline["value"])
            for point in points:
                self.assertLessEqual(point["observed_days"], point["elapsed_days"])
                self.assertEqual(point["state"], "missing" if point["value"] is None else "natural_zero" if point["value"] == 0 else "positive")
            if scenario == "weekly_insufficient":
                self.assertEqual(observed, 3)
            if scenario == "weekly_empty":
                self.assertEqual(observed, 0)
                self.assertTrue(all(point["value"] is None for point in points))
        if scenario == "weekly_partial":
            self.assertEqual(body["period"]["elapsed_days"], 4)
            self.assertTrue(body["period"]["is_partial"])
        return body

    def test_normal(self):
        self.assert_weekly("normal")

    def test_partial(self):
        self.assert_weekly("weekly_partial")

    def test_hidden(self):
        self.assert_weekly("weekly_hidden")

    def test_empty(self):
        body = self.assert_weekly("weekly_empty")
        self.assertNotIn("night_hrv_ms", [metric["metric_type"] for metric in body["metrics"]])

    def test_insufficient(self):
        self.assert_weekly("weekly_insufficient")

    def test_failed(self):
        code, body = self.fetch("weekly_failed")
        self.assertEqual((code, body), (429, {"error": "busy"}))

    def test_invalid_zero_week(self):
        self.assertEqual(self.fetch("normal", "week_id=2026-W00"), (400, {"error": "invalid_request"}))

    def test_nonexistent_week_53(self):
        self.assertEqual(self.fetch("normal", "week_id=2025-W53"), (400, {"error": "invalid_request"}))

    def test_future_week(self):
        self.assertEqual(self.fetch("normal", "week_id=2026-W52"), (400, {"error": "invalid_request"}))

    def test_invalid_query_shape_or_unrepresentable_week(self):
        for query in ["week_id=2026-W49&week_id=2026-W48", "member_id=a&member_id=b", "unknown=x",
                      "week_id", "week_id=", "week_id=0001-W01", "week_id=0000-W49"]:
            with self.subTest(query=query):
                self.assertEqual(self.fetch("normal", query), (400, {"error": "invalid_request"}))

    def test_valid_iso_week_and_partial_today_boundary(self):
        code, historical = self.fetch("weekly_partial", "week_id=2020-W53")
        self.assertEqual(code, 200)
        self.assertEqual(historical["period"]["end_date"], "2021-01-03")
        self.assertFalse(historical["period"]["is_partial"])
        self.assertEqual(historical["period"]["elapsed_days"], 7)
        self.assertEqual(self.fetch("weekly_partial", "week_id=2026-W50"), (400, {"error": "invalid_request"}))
        code, current = self.fetch("normal", "week_id=2026-W50")
        self.assertEqual(code, 200)
        self.assertEqual(current["period"]["elapsed_days"], 1)
        self.assertTrue(current["period"]["is_partial"])
        self.assertTrue(all(metric["points"][-1]["observed_days"] <= 1 for metric in current["metrics"]))


if __name__ == "__main__":
    unittest.main()
