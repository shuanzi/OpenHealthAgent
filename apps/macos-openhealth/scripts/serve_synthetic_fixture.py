#!/usr/bin/env python3
"""Loopback-only visual acceptance fixture. All values are synthetic; never reads personal files."""
import argparse
import base64
import copy
import datetime
import json
import re
from statistics import mean
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, parse_qsl, urlparse

ROOT = Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--port", type=int, default=19876)
parser.add_argument("--scenario", choices=["normal", "zero_missing", "empty", "auth", "paused", "paused_readable", "signing", "loading",
    "weekly_partial", "weekly_hidden", "weekly_empty", "weekly_insufficient", "weekly_unavailable", "weekly_failed"], default="normal")
parser.add_argument("--backend-snapshot", action="store_true", help="Use the SQLCipher synthetic response snapshot")
parser.add_argument("--weekly-review", action="store_true", help="Enable synthetic weekly archive and 12-week trends")
args = parser.parse_args()
fixture_name = "backend-wire-v2.json" if args.backend_snapshot else "wire-v2.json"
FIXTURES = json.loads((ROOT / "Tests/OpenHealthMacTests/Fixtures" / fixture_name).read_text())
TOKEN = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
config_path = ROOT / "dist/synthetic-desktop-read.json"
config_path.parent.mkdir(exist_ok=True)
config_path.write_text(json.dumps({"protocol": "oha-desktop-read-v2", "origin": f"http://127.0.0.1:{args.port}", "token": TOKEN, "token_id": "synthetic", "issued_at": "2026-11-29T00:00:00Z"}))
config_path.chmod(0o600)

SYNTHETIC_MEMBER = "00000000-0000-0000-0000-000000000001"


def weekly_fixture(scenario, week_id="2026-W49"):
    """Deterministic public-shape data; no warehouse or personal configuration access."""
    year, week = week_id.split("-W")
    monday = datetime.date.fromisocalendar(int(year), int(week), 1)
    today = datetime.date(2026, 12, 3 if scenario == "weekly_partial" else 7)
    anchor_end = min(monday + datetime.timedelta(days=6), today)
    elapsed_days = (anchor_end - monday).days + 1
    partial = elapsed_days < 7
    hidden = scenario == "weekly_hidden"
    weeks = []
    for index in range(12):
        start = monday + datetime.timedelta(weeks=index - 11)
        iso = start.isocalendar()
        weeks.append(dict(week_id=f"{iso.year:04d}-W{iso.week:02d}", start_date=start.isoformat(),
                          end_date=(start + datetime.timedelta(days=6)).isoformat(), period_days=7,
                          elapsed_days=elapsed_days if index == 11 else 7,
                          is_report_week=index == 11, is_partial=partial and index == 11))
    metrics = []
    definitions = [("steps", "步数", "count/day", "days", 7400),
                   ("exercise_minutes", "锻炼时长", "min/day", "days", 34),
                   ("sleep_duration_h", "实际睡眠", "h/night", "nights", 7.2),
                   ("resting_heart_rate_bpm", "静息心率", "bpm", "days", 61.5),
                   ("night_hrv_ms", "夜间 HRV", "ms", "nights", 45)]
    for metric, label, unit, denominator, base in definitions:
        points = []
        for index, source in enumerate(weeks):
            missing = index == 5 or scenario == "weekly_empty"
            # Only three real valid days remain in W-4...W-1 for this scenario.
            if scenario == "weekly_insufficient" and 7 <= index <= 10:
                missing = index != 10
            zero = metric in ("steps", "exercise_minutes") and index == 8
            observed = 0 if missing else 3 if scenario == "weekly_insufficient" and index == 10 else max(1, source["elapsed_days"] - (index % 2))
            point = {key: value for key, value in source.items() if key != "period_days"}
            point.update(value=None if missing else 0 if zero else round(base * [0.92, 1.04, 1.12, 0.96][index % 4], 1),
                         state="missing" if missing else "natural_zero" if zero else "positive",
                         observed_days=observed)
            points.append(point)
        if metric == "night_hrv_ms" and not any(point["observed_days"] for point in points):
            continue
        baseline_points = points[7:11]
        observed_days = sum(point["observed_days"] for point in baseline_points)
        status = "hidden" if hidden else "ready" if observed_days >= 7 else "insufficient_data"
        # Each synthetic week's observed days share the same value. Expand those
        # observations to apply the endpoint's valid-day-weighted baseline exactly.
        baseline_values = [point["value"] for point in baseline_points
                           for _ in range(point["observed_days"])]
        metrics.append(dict(metric_type=metric, label=label, unit=unit,
                            aggregation="nightly_mean" if denominator == "nights" else "daily_mean",
                            denominator_unit=denominator, points=points,
                            baseline_4w=dict(status=status, value=mean(baseline_values) if status == "ready" else None,
                                             observed_days=observed_days,
                                             window_start=(monday - datetime.timedelta(days=28)).isoformat(),
                                             window_end=(monday - datetime.timedelta(days=1)).isoformat(),
                                             includes_previous_week=True, min_observed_days=7)))
    return dict(member_id=SYNTHETIC_MEMBER, review_week_id=week_id, timezone="Asia/Shanghai",
                as_of_date=anchor_end.isoformat(), hide_scores_mode=hidden,
                period={key: value for key, value in weeks[-1].items() if key != "is_report_week"},
                weeks=weeks, metrics=metrics,
                data_note="缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径。")


def weekly_records(scenario="normal"):
    markdown = """## 本周核心指标对比

| 指标 | 本周（有效天数） | 上周 | 前 4 周个人基线 |
| --- | --- | --- | --- |
| **日均步数** | 7,420 步（7/7天） | 6,910 步 | 6,850 步（26天） |
| 实际睡眠 | 7.2 小时（6/7晚） | 7.0 小时 | 7.0 小时（24晚） |

### 值得肯定的坚持

- **持续记录**：12 周中有 11 周具备客观观测。
- 缺测周断线，实测零值用空心圆表达。

1. 继续观察自己的节奏。
2. 所有数字均为合成示例。

## 安全文本与宽表

[链接](https://example.test) ![图片](https://example.test/image) <a href="file:///tmp">原样文本</a>

| 指标 | 本周 | 上周 | 基线 | 评注 |
| --- | --- | --- | --- | --- |
| 步数 | 7420 | 6910 | 6850 | 五列表格在窄屏横向滚动，长评注保持换行。 |

| 格式不完整 | 原文保留 |
| 只有一列 |
"""
    items = []
    for index, (key, title) in enumerate([("weekly_review_2026_W49", "2026 年第 49 周健康复盘"),
                                         ("evening_review_2026-12-07", "普通晚间复盘（无趋势请求）")]):
        hidden = scenario == "weekly_hidden"
        items.append(dict(record_id=f"00000000-0000-0000-0000-{index + 20:012d}", record_type="monitoring_record",
                          local_date="2026-12-07", record_key=key, title="隐藏分数模式下的归档" if hidden else title,
                          summary_markdown="隐藏分数模式已开启，归档正文按服务端定性投影展示。" if hidden else markdown,
                          payload_json={} if hidden else {"synthetic": True}, model_label="合成 Personal Agent",
                          created_at="2026-12-07T00:00:00Z", updated_at="2026-12-07T00:00:00Z"))
    return dict(items=items, next_cursor=None, prev_cursor=None, limit=30, has_more=False)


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
        if args.weekly_review:
            if url.path == "/local/v2/members":
                return self.respond(200, {"items": [dict(member_id=SYNTHETIC_MEMBER, slug="synthetic", display_name="合成成员",
                    role="owner", is_primary=True, device_count=1, last_ingested_at="2026-12-07T00:00:00Z",
                    agent_token_count=1, webhook_status="disabled")]})
            if url.path == "/local/v2/records":
                return self.respond(200, weekly_records(scenario))
            if url.path == "/local/v2/weekly-review-trends":
                try:
                    items = parse_qsl(url.query, keep_blank_values=True, strict_parsing=True) if url.query else []
                    names = [name for name, _ in items]
                    if len(set(names)) != len(names) or not set(names) <= {"member_id", "week_id"}:
                        raise ValueError("invalid query parameters")
                    params = dict(items)
                    week_id = params.get("week_id", "2026-W49")
                    if not re.fullmatch(r"\d{4}-W(0[1-9]|[1-4]\d|5[0-3])", week_id, re.ASCII):
                        raise ValueError("invalid ISO week")
                    start = datetime.date.fromisocalendar(int(week_id[:4]), int(week_id[6:]), 1)
                    today = datetime.date(2026, 12, 3 if scenario == "weekly_partial" else 7)
                    if start.toordinal() <= 119 or start > today:
                        raise ValueError("unrepresentable or future ISO week")
                except (ValueError, OverflowError):
                    return self.respond(400, {"error": "invalid_request"})
                if scenario == "weekly_unavailable":
                    return self.respond(404, {"error": "not_found"})
                if scenario == "weekly_failed":
                    return self.respond(429, {"error": "busy"})
                if scenario == "loading":
                    import time
                    time.sleep(4)
                return self.respond(200, weekly_fixture(scenario, week_id))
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
