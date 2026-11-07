"""Opt-in private summary reader for the RW3 synthetic protocol trial."""

import hashlib
import hmac
import json
import os
import re
import time

from fastapi import HTTPException, Request
from starlette.responses import JSONResponse, Response

from .audit import AuditRepository
from .config import ConfigError
from .secure_auth import credential_active
from .summary import SummaryRepository


SUMMARY_PATH = "/api/v1/integrations/summary"
FIELDS = ("context_id", "summary_version", "generated_at", "period", "data_quality", "daily_metrics")


def render_markdown(view):
    period = view["period"]
    lines = [
        "# 七天健康摘要", "",
        f"日期范围：{period['start_date']} 至 {period['end_date']}（{period['days']} 天）",
        f"生成时间：{view['generated_at']}", f"摘要版本：{view['summary_version']}",
        f"上下文：{view['context_id']}", "", "## 数据质量",
    ]
    for name, value in view["data_quality"].items():
        lines.append(f"- {name}: {json.dumps(value, ensure_ascii=False)}")
    lines.extend(["", "## 每日聚合"])
    for daily in view["daily_metrics"]:
        lines.extend(["", f"### {daily['date']}"])
        for name, value in daily.items():
            if name != "date":
                lines.append(f"- {name}: {value}")
    if not view["daily_metrics"]:
        lines.append("此期间没有可用的每日聚合。")
    return "\n".join(lines) + "\n"


def install_private_reader(private, config):
    digest = os.getenv("RW3_READER_SHA256", "")
    expiry = os.getenv("RW3_READER_EXPIRES_AT", "")
    if not (digest or expiry):
        return
    if (config.environment != "test" or not re.fullmatch(r"[0-9a-f]{64}", digest)
            or not re.fullmatch(r"[0-9]{1,12}", expiry)):
        raise ConfigError("invalid synthetic integration reader configuration")
    for existing in [config.openclaw_context_token, config.db_key, *config.allowed_devices.values()]:
        if existing and hmac.compare_digest(hashlib.sha256(existing.encode()).hexdigest(), digest):
            raise ConfigError("integration reader requires a separate credential")
    expires_at = int(expiry)
    audit = AuditRepository(config)

    @private.get(SUMMARY_PATH)
    def summary(request: Request):
        def record(outcome):
            audit.write(actor="rw3-private-reader" if authenticated else "unknown",
                        action="integration.summary.query", resource_type="summary",
                        scope={"days": 7}, metadata={"outcome": outcome})

        auth = request.headers.getlist("authorization")
        bearer = re.fullmatch(r"Bearer ([!-~]{32,256})", auth[0]) if len(auth) == 1 else None
        authenticated = bool(
            bearer and time.time() < expires_at
            and hmac.compare_digest(hashlib.sha256(bearer[1].encode()).hexdigest(), digest)
            and credential_active(config, bearer[1])
        )
        if not authenticated:
            record("denied")
            raise HTTPException(401, "invalid reader credential")
        if request.url.query:
            record("out-of-scope")
            raise HTTPException(403, "fixed summary scope")
        accept = request.headers.get("accept", "application/json")
        if accept not in ("application/json", "*/*", "text/markdown"):
            record("unsupported-format")
            raise HTTPException(406, "unsupported representation")
        try:
            with private.state.summary_lock:
                context = SummaryRepository(config, config.inbox_dir).build_context(
                    days=7, scope="summary", write_files=False
                )
            view = {field: context[field] for field in FIELDS}
            headers = {"Cache-Control": "no-store", "Vary": "Accept"}
            if accept == "text/markdown":
                response = Response(render_markdown(view), media_type="text/markdown", headers=headers)
            else:
                response = JSONResponse(view, headers=headers)
        except Exception:
            record("failed")
            raise
        record("allowed")
        return response
