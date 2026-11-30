#!/usr/bin/env python3
"""Loopback-only visual acceptance fixture. All values are synthetic; never reads personal files."""
import argparse
import base64
import copy
import datetime
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--port", type=int, default=19876)
parser.add_argument("--scenario", choices=["normal", "zero_missing", "empty", "auth", "paused", "paused_readable", "signing", "loading"], default="normal")
parser.add_argument("--backend-snapshot", action="store_true", help="Use the SQLCipher synthetic response snapshot")
args = parser.parse_args()
fixture_name = "backend-wire-v2.json" if args.backend_snapshot else "wire-v2.json"
FIXTURES = json.loads((ROOT / "Tests/OpenHealthMacTests/Fixtures" / fixture_name).read_text())
TOKEN = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
config_path = ROOT / "dist/synthetic-desktop-read.json"
config_path.parent.mkdir(exist_ok=True)
config_path.write_text(json.dumps({"protocol": "oha-desktop-read-v2", "origin": f"http://127.0.0.1:{args.port}", "token": TOKEN, "token_id": "synthetic", "issued_at": "2026-11-29T00:00:00Z"}))
config_path.chmod(0o600)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass  # No request, payload, or credential logs.

    def do_GET(self):
        # A disposable ignored file permits scenario changes without touching production state.
        scenario_file = ROOT / "dist/synthetic-scenario.txt"
        scenario = scenario_file.read_text().strip() if scenario_file.exists() else args.scenario
        if self.headers.get("Authorization") != f"Bearer {TOKEN}" or scenario == "auth":
            return self.respond(401, {"detail": "unauthorized"})
        url = urlparse(self.path)
        query = parse_qs(url.query)
        key = {"/local/v2/status": "status", "/local/v2/overview": "overview", "/local/v2/days": "days", "/local/v2/metrics/catalog": "catalog", "/local/v2/sleep/segments": "sleep", "/local/v2/workouts": "workouts", "/local/v2/sync/pipeline": "pipeline", "/local/v2/audit/events": "audit"}.get(url.path)
        if url.path.endswith("/trend"):
            key = "trend"
        elif url.path.endswith("/samples"):
            key = "samples"
        if key is None:
            return self.respond(404, {"detail": "not_found"})
        body = copy.deepcopy(FIXTURES[key])
        if key == "status":
            if scenario == "empty":
                body["has_ingested_data"] = False
            if scenario in ("paused", "paused_readable"):
                body["processor_status"] = "paused_key"
                body["database_ready"] = scenario == "paused_readable"
            if scenario == "signing":
                body["signing_profiles"][0].update(expires_at="2026-12-01T00:00:00Z", days_remaining=2, severity="warning", observed_at="2026-11-29T00:00:00Z")
        elif scenario == "paused":
            return self.respond(503, {"error": "paused_key"})
        if key == "overview" and scenario != "zero_missing":
            body["kpis"]["steps"].update(state="positive", value=8420, seven_day_avg=8302)
            body["kpis"]["sleep_hours"].update(state="positive", value=7.4)
            body["brief"].update(headline="合成示例：已记录今日健康数据", summary_paragraphs=["已入库步数 8,420 步，实际睡眠 7.4 小时。", "静息心率 58 次/分。仅用于界面验收，所有数值均为合成数据。"])
        if key in ("trend", "samples"):
            body["metric_type"] = url.path.split("/")[-2]
        if key == "sleep" and query.get("date") and query["date"][0] != body["attributed_local_date"]:
            body["attributed_local_date"] = query["date"][0]
            body["segments"] = []
            body["summary"] = {"state": "missing", "asleep_total_minutes": None, "in_bed_minutes": None,
                               "awake_minutes": None, "stage_minutes": {stage: None for stage in body["summary"]["stage_minutes"]}}
        if key == "days":
            base = body["items"][0]
            body["items"] = []
            for i in range(7):
                day = copy.deepcopy(base)
                day["local_date"] = (datetime.date(2026, 11, 29) - datetime.timedelta(days=i)).isoformat()
                day["steps"] = [8420, 0, None, 7200, 9100, 4300, 8000][i]
                body["items"].append(day)
        if scenario == "empty" and key == "pipeline":
            body["items"] = []
            body["counts"] = {name: 0 for name in body["counts"]}
        if scenario == "loading" and key != "status":
            import time
            time.sleep(2)
        self.respond(200, body)

    def respond(self, status, body):
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


print(f"Synthetic fixture only; OHA_DESKTOP_CONFIG={config_path}", flush=True)
ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
