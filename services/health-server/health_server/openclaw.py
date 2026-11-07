from __future__ import annotations

import json
import os
import sqlite3
import uuid
from datetime import date, datetime, timedelta
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from .audit import AuditRepository
from .secure_auth import is_secure
from .database import connect, utc_now_iso
from .logging import redact_for_log
from .summary import SummaryRepository


ALLOWED_EVENT_TYPES = {
    "health.daily.updated",
    "health.sleep.updated",
    "health.workout.created",
}
ALLOWED_CONSUMER = "health-assistant"
RAW_BOOKKEEPING_EVENT_TYPE = "health.raw.ingested"
REPORT_FIELDS = {
    "request_id",
    "agent_id",
    "report_type",
    "title",
    "observation",
    "evidence",
    "explanation",
    "suggestion",
    "confidence",
    "feedback_hint",
    "data_range",
    "source_context_hash",
    "model_profile",
    "query_scope",
    "used_summary_version",
    "data_quality",
    "context_id",
}
AUDIT_FIELDS = {
    "request_id",
    "agent_id",
    "tool_name",
    "status",
    "query_scope",
    "date_range",
    "result_type",
    "user_visible_action",
}
LOCAL_MODEL_PROFILE = "ollama/qwen3.5:9b"
FEEDBACK_HINT = "可将这份简报标记为有用、无用或不准确。"
MIN_PERSONAL_BASELINE_COUNT = 2
EVENT_VISIBILITY_LEASE_SECONDS = 60
TODAY_BRIEF_METRICS = [
    ("steps", ""),
    ("sleep_duration_h", " h"),
    ("workout_count", ""),
]
QUERY_SCOPE_KEYS = {"scope", "purpose", "metric", "granularity", "days"}
DATE_RANGE_KEYS = {"start_date", "end_date"}
QUERY_SCOPE_ENUMS = {
    "scope": {"summary"},
    "purpose": {"interactive_context", "today_brief"},
    "metric": {"core_metrics"},
    "granularity": {"daily"},
}


class OpenClawValidationError(ValueError):
    pass


class OpenClawConflictError(RuntimeError):
    pass


class OpenClawNotFoundError(LookupError):
    pass


class OpenClawRepository:
    def __init__(self, db_path: Path, inbox_dir: Path) -> None:
        self.db_path = db_path
        self.inbox_dir = Path(inbox_dir)

    def list_events(self, consumer: str, limit: int) -> List[Dict[str, Any]]:
        _validate_consumer(consumer)
        if limit < 1 or limit > 100:
            raise OpenClawValidationError("limit must be between 1 and 100")
        now = utc_now_iso()
        lease_until = (
            datetime.fromisoformat(now)
            + timedelta(seconds=EVENT_VISIBILITY_LEASE_SECONDS)
        ).isoformat()
        placeholders = ",".join("?" for _ in ALLOWED_EVENT_TYPES)
        query = """
            SELECT id, event_type, payload_json, created_at
            FROM event_outbox
            WHERE status = 'pending'
              AND (next_retry_at IS NULL OR next_retry_at <= ?)
              AND event_type IN (%s)
            ORDER BY created_at, id
        """ % placeholders
        with connect(self.db_path) as connection:
            connection.execute("BEGIN IMMEDIATE")
            raw_event_ids = connection.execute(
                """
                SELECT id
                FROM event_outbox
                WHERE status = 'pending' AND event_type = ?
                ORDER BY created_at, id
                """,
                (RAW_BOOKKEEPING_EVENT_TYPE,),
            ).fetchall()
            for (event_id,) in raw_event_ids:
                updated = connection.execute(
                    """
                    UPDATE event_outbox
                    SET status = 'consumed', consumed_at = ?
                    WHERE id = ? AND status = 'pending' AND event_type = ?
                    """,
                    (utc_now_iso(), event_id, RAW_BOOKKEEPING_EVENT_TYPE),
                )
                if updated.rowcount:
                    _insert_audit(
                        connection,
                        actor=ALLOWED_CONSUMER,
                        action="event.bookkeeping.consume",
                        resource_type="event_outbox",
                        resource_id=event_id,
                        scope={"consumer": consumer},
                        metadata={
                            "status": "consumed",
                            "reason": "not-openclaw-event",
                        },
                    )
            rows = connection.execute(
                query,
                (now, *sorted(ALLOWED_EVENT_TYPES)),
            )
            events = []
            for event_id, event_type, payload_json, created_at in rows:
                try:
                    payload = json.loads(payload_json)
                except (TypeError, json.JSONDecodeError):
                    payload = None
                if not _is_light_event_payload(payload):
                    connection.execute(
                        """
                        UPDATE event_outbox
                        SET status = 'failed', attempts = attempts + 1,
                            next_retry_at = NULL,
                            error_message = 'invalid-light-event-payload'
                        WHERE id = ? AND status = 'pending'
                        """,
                        (event_id,),
                    )
                    _insert_audit(
                        connection,
                        actor=ALLOWED_CONSUMER,
                        action="event.invalid",
                        resource_type="event_outbox",
                        resource_id=event_id,
                        metadata={"reason": "invalid-light-event-payload"},
                    )
                    continue
                connection.execute(
                    """
                    UPDATE event_outbox
                    SET attempts = attempts + 1,
                        next_retry_at = ?,
                        delivered_at = COALESCE(delivered_at, ?),
                        error_message = NULL
                    WHERE id = ? AND status = 'pending'
                    """,
                    (lease_until, now, event_id),
                )
                events.append(
                    {
                        "event_id": event_id,
                        "event_type": event_type,
                        "affected_dates": payload["affected_dates"],
                        "changed_metrics": payload["changed_metrics"],
                        "context_url": "/api/v1/openclaw/context?days=7",
                        "created_at": created_at,
                    }
                )
                if len(events) == limit:
                    break
            _insert_audit(
                connection,
                actor=ALLOWED_CONSUMER,
                action="events.list",
                resource_type="event_outbox",
                scope={"consumer": consumer, "limit": limit},
                metadata={"result_count": len(events)},
            )
        return events

    def ack_event(
        self, event_id: str, consumer: str, request_id: str
    ) -> Dict[str, str]:
        _validate_consumer(consumer)
        if not isinstance(event_id, str) or not event_id.strip():
            raise OpenClawValidationError("event_id must be a non-empty string")
        request_id = _bounded_text(request_id, "request_id")
        with connect(self.db_path) as connection:
            connection.execute("BEGIN IMMEDIATE")
            row = connection.execute(
                "SELECT event_type, status FROM event_outbox WHERE id = ?",
                (event_id,),
            ).fetchone()
            if row is None or row[0] not in ALLOWED_EVENT_TYPES:
                raise OpenClawNotFoundError("event not found")
            if row[1] not in {"pending", "consumed"}:
                raise OpenClawValidationError("event cannot be acknowledged")
            expected_request_id = "event:%s" % event_id
            if request_id != expected_request_id:
                raise OpenClawValidationError("request_id must match event:<event_id>")
            report_id = _today_brief_report_id(request_id)
            report = connection.execute(
                """
                SELECT 1 FROM insights
                WHERE id = ? AND insight_type = 'today_brief'
                  AND created_by = ? AND status = 'active'
                """,
                (report_id, ALLOWED_CONSUMER),
            ).fetchone()
            if report is None:
                raise OpenClawValidationError("matching Today Brief report is required")
            if row[1] != "consumed":
                connection.execute(
                    """
                    UPDATE event_outbox
                    SET status = 'consumed', consumed_at = ?,
                        next_retry_at = NULL, error_message = NULL
                    WHERE id = ?
                    """,
                    (utc_now_iso(), event_id),
                )
            _insert_audit(
                connection,
                actor=ALLOWED_CONSUMER,
                action="event.ack",
                resource_type="event_outbox",
                resource_id=event_id,
                scope={"consumer": consumer},
                metadata={"request_id": request_id, "status": "acked"},
            )
        return {"event_id": event_id, "status": "acked"}

    def write_tool_audit(self, payload: Dict[str, Any]) -> str:
        _require_exact_fields(
            payload,
            required={"request_id", "agent_id", "tool_name", "status"},
            allowed=AUDIT_FIELDS,
        )
        request_id = _required_text(payload, "request_id")
        agent_id = _required_text(payload, "agent_id")
        if agent_id != ALLOWED_CONSUMER:
            raise OpenClawValidationError("agent_id must be health-assistant")
        tool_name = _required_text(payload, "tool_name")
        status = _required_text(payload, "status")
        if status not in {"requested", "success", "failed", "blocked"}:
            raise OpenClawValidationError("invalid audit status")
        query_scope = _validate_query_scope(payload.get("query_scope", {}))
        date_range = _validate_date_range(payload.get("date_range", {}))
        result_type = _optional_text(payload, "result_type")
        user_visible_action = payload.get("user_visible_action", False)
        if not isinstance(user_visible_action, bool):
            raise OpenClawValidationError("user_visible_action must be boolean")
        scope = {"query_scope": query_scope, "date_range": date_range}
        metadata = {
            "request_id": request_id,
            "tool_name": tool_name,
            "status": status,
            "result_type": result_type,
            "user_visible_action": user_visible_action,
        }
        _ensure_small_json(scope)
        _ensure_small_json(metadata)
        return AuditRepository(self.db_path).write(
            actor=agent_id,
            action="tool.call",
            resource_type="openclaw_tool",
            resource_id=request_id,
            scope=scope,
            metadata=metadata,
        )

    def write_report(self, payload: Dict[str, Any]) -> Dict[str, str]:
        _require_exact_fields(payload, required=REPORT_FIELDS, allowed=REPORT_FIELDS)
        text_fields = {
            key: _required_text(payload, key)
            for key in [
                "request_id",
                "agent_id",
                "report_type",
                "title",
                "observation",
                "explanation",
                "suggestion",
                "confidence",
                "feedback_hint",
                "source_context_hash",
                "model_profile",
                "used_summary_version",
                "context_id",
            ]
        }
        if text_fields["agent_id"] != ALLOWED_CONSUMER:
            raise OpenClawValidationError("agent_id must be health-assistant")
        if text_fields["report_type"] != "today_brief":
            raise OpenClawValidationError("report_type must be today_brief")

        report_id = _today_brief_report_id(text_fields["request_id"])
        query_scope = _validate_query_scope(payload.get("query_scope"), complete=True)
        days = query_scope["days"]
        context = SummaryRepository(self.db_path, self.inbox_dir).build_context(
            days=days,
            scope="summary",
            write_files=False,
        )
        expected = build_controlled_today_brief(context)
        evidence = _validate_evidence(payload.get("evidence"))
        data_range = _validate_date_range(payload.get("data_range"), complete=True)
        data_quality = _optional_object(payload, "data_quality")
        submitted = {
            "title": text_fields["title"],
            "observation": text_fields["observation"],
            "evidence": evidence,
            "explanation": text_fields["explanation"],
            "suggestion": text_fields["suggestion"],
            "confidence": text_fields["confidence"],
            "feedback_hint": text_fields["feedback_hint"],
        }
        if submitted != expected:
            raise OpenClawValidationError("report must match the controlled Today Brief template")
        expected_range = {
            "start_date": context["period"]["start_date"],
            "end_date": context["period"]["end_date"],
        }
        expected_scope = _today_brief_scope(days)
        if (
            text_fields["context_id"] != context["context_id"]
            or text_fields["source_context_hash"] != context["context_id"]
            or text_fields["model_profile"] != LOCAL_MODEL_PROFILE
            or text_fields["used_summary_version"] != context["summary_version"]
            or data_range != expected_range
            or query_scope != expected_scope
            or data_quality != context["data_quality"]
        ):
            raise OpenClawValidationError("report provenance does not match current context")

        created_at = utc_now_iso()
        artifact = {
            "report_id": report_id,
            "report_type": text_fields["report_type"],
            "title": text_fields["title"],
            "observation": text_fields["observation"],
            "evidence": evidence,
            "explanation": text_fields["explanation"],
            "suggestion": text_fields["suggestion"],
            "confidence": text_fields["confidence"],
            "feedback_hint": text_fields["feedback_hint"],
            "data_range": data_range,
            "source_context_hash": text_fields["source_context_hash"],
            "model_profile": text_fields["model_profile"],
            "query_scope": query_scope,
            "used_summary_version": text_fields["used_summary_version"],
            "data_quality": data_quality,
            "context_id": text_fields["context_id"],
            "created_at": created_at,
        }
        with connect(self.db_path) as connection:
            existing = _load_report_artifact(connection, report_id)
            if existing is not None:
                artifact, report_status = _resolve_existing_report(
                    connection,
                    text_fields["request_id"],
                    report_id,
                    existing,
                    artifact,
                )
        if existing is not None:
            self._materialize_report(artifact)
            return {"report_id": report_id, "status": report_status}

        report_status = "written"
        with connect(self.db_path) as connection:
            connection.execute("BEGIN IMMEDIATE")
            existing = _load_report_artifact(connection, report_id)
            if existing is None:
                connection.execute(
                    """
                    INSERT INTO insights(
                      id, insight_type, title, observation, evidence_json,
                      explanation, suggestion, confidence, data_range_json,
                      source_context_hash, model_profile, query_scope_json,
                      used_summary_version, data_quality_json,
                      status, created_by, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)
                    """,
                    (
                        report_id,
                        text_fields["report_type"],
                        text_fields["title"],
                        text_fields["observation"],
                        _stable_json(evidence),
                        text_fields["explanation"],
                        text_fields["suggestion"],
                        text_fields["confidence"],
                        _stable_json(data_range),
                        text_fields["source_context_hash"],
                        text_fields["model_profile"],
                        _stable_json(query_scope),
                        text_fields["used_summary_version"],
                        _stable_json(data_quality),
                        text_fields["agent_id"],
                        created_at,
                    ),
                )
                audit_scope = {
                    "report_type": "today_brief",
                    "data_range": data_range,
                    "query_scope": query_scope,
                    "data_quality": data_quality,
                }
                audit_metadata = {
                    "request_id": text_fields["request_id"],
                    "result_type": "insight",
                    "confidence": text_fields["confidence"],
                    "source_context_hash": text_fields["source_context_hash"],
                    "model_profile": text_fields["model_profile"],
                    "used_summary_version": text_fields["used_summary_version"],
                }
                _insert_audit(
                    connection,
                    actor=text_fields["agent_id"],
                    action="report.write",
                    resource_type="openclaw_report",
                    resource_id=report_id,
                    scope=audit_scope,
                    metadata=audit_metadata,
                )
                _insert_audit(
                    connection,
                    actor=text_fields["agent_id"],
                    action="insight.generate",
                    resource_type="insight",
                    resource_id=report_id,
                    scope=audit_scope,
                    metadata=audit_metadata,
                )
            else:
                artifact, report_status = _resolve_existing_report(
                    connection,
                    text_fields["request_id"],
                    report_id,
                    existing,
                    artifact,
                )
        self._materialize_report(artifact)
        return {"report_id": report_id, "status": report_status}

    def _materialize_report(self, artifact: Dict[str, Any]) -> None:
        if is_secure(self.db_path):
            return
        report_dir = self.inbox_dir / "openclaw"
        report_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(report_dir, 0o700)
        destination = report_dir / "today-brief.json"
        temporary = report_dir / (".today-brief.%s.tmp" % uuid.uuid4())
        try:
            descriptor = os.open(
                temporary,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                0o600,
            )
            try:
                stream = os.fdopen(descriptor, "w", encoding="utf-8")
            except Exception:
                os.close(descriptor)
                raise
            with stream:
                stream.write(
                    json.dumps(
                        artifact, sort_keys=True, indent=2, ensure_ascii=False
                    )
                    + "\n"
                )
            os.chmod(temporary, 0o600)
            temporary.replace(destination)
            os.chmod(destination, 0o600)
        finally:
            temporary.unlink(missing_ok=True)

    def _audit(
        self,
        action: str,
        resource_type: str,
        resource_id: Optional[str] = None,
        scope: Optional[Dict[str, Any]] = None,
        metadata: Optional[Dict[str, Any]] = None,
    ) -> str:
        return AuditRepository(self.db_path).write(
            actor="health-assistant",
            action=action,
            resource_type=resource_type,
            resource_id=resource_id,
            scope=scope,
            metadata=metadata,
        )


def _validate_consumer(consumer: str) -> None:
    if consumer != ALLOWED_CONSUMER:
        raise OpenClawValidationError("consumer must be health-assistant")


def _is_light_event_payload(value: Any) -> bool:
    return (
        isinstance(value, dict)
        and isinstance(value.get("affected_dates"), list)
        and all(isinstance(item, str) for item in value["affected_dates"])
        and isinstance(value.get("changed_metrics"), list)
        and all(isinstance(item, str) for item in value["changed_metrics"])
    )


def _require_exact_fields(payload: Dict[str, Any], required, allowed) -> None:
    if not isinstance(payload, dict):
        raise OpenClawValidationError("payload must be an object")
    missing = set(required) - set(payload)
    extra = set(payload) - set(allowed)
    if missing:
        raise OpenClawValidationError("missing fields: %s" % ", ".join(sorted(missing)))
    if extra:
        raise OpenClawValidationError("unsupported fields: %s" % ", ".join(sorted(extra)))


def _required_text(payload: Dict[str, Any], key: str) -> str:
    return _bounded_text(payload.get(key), key)


def _bounded_text(value: Any, key: str) -> str:
    if not isinstance(value, str) or not value.strip() or len(value) > 2000:
        raise OpenClawValidationError("%s must be a bounded non-empty string" % key)
    return value.strip()


def _optional_text(payload: Dict[str, Any], key: str) -> Optional[str]:
    value = payload.get(key)
    if value is None:
        return None
    if not isinstance(value, str) or len(value) > 2000:
        raise OpenClawValidationError("%s must be a bounded string" % key)
    return value


def _optional_object(payload: Dict[str, Any], key: str) -> Dict[str, Any]:
    value = payload.get(key, {})
    if not isinstance(value, dict):
        raise OpenClawValidationError("%s must be an object" % key)
    _ensure_small_json(value)
    return value


def _validate_query_scope(value: Any, complete: bool = False) -> Dict[str, Any]:
    if not isinstance(value, dict) or set(value) - QUERY_SCOPE_KEYS:
        raise OpenClawValidationError("query_scope contains unsupported fields")
    if complete and set(value) != QUERY_SCOPE_KEYS:
        raise OpenClawValidationError("query_scope must be complete")
    result: Dict[str, Any] = {}
    for key, item in value.items():
        if key == "days":
            if isinstance(item, bool) or not isinstance(item, int) or not 1 <= item <= 90:
                raise OpenClawValidationError("query_scope.days must be between 1 and 90")
            result[key] = item
        else:
            item = _bounded_text(item, "query_scope.%s" % key)
            if item not in QUERY_SCOPE_ENUMS[key]:
                raise OpenClawValidationError("invalid query_scope.%s" % key)
            result[key] = item
    return result


def _validate_date_range(value: Any, complete: bool = False) -> Dict[str, str]:
    if not isinstance(value, dict) or set(value) - DATE_RANGE_KEYS:
        raise OpenClawValidationError("date_range contains unsupported fields")
    if complete and set(value) != DATE_RANGE_KEYS:
        raise OpenClawValidationError("date_range must be complete")
    result = {}
    parsed = {}
    for key, item in value.items():
        item = _bounded_text(item, "date_range.%s" % key)
        try:
            parsed[key] = date.fromisoformat(item)
        except ValueError as exc:
            raise OpenClawValidationError(
                "date_range.%s must be a valid YYYY-MM-DD date" % key
            ) from exc
        if parsed[key].isoformat() != item:
            raise OpenClawValidationError(
                "date_range.%s must be a valid YYYY-MM-DD date" % key
            )
        result[key] = item
    if parsed.get("start_date") and parsed.get("end_date"):
        if parsed["start_date"] > parsed["end_date"]:
            raise OpenClawValidationError("date_range start_date must not exceed end_date")
    return result


def _validate_evidence(value: Any) -> List[Dict[str, str]]:
    if not isinstance(value, list) or len(value) > 50:
        raise OpenClawValidationError("evidence must be a bounded array")
    result = []
    for item in value:
        if not isinstance(item, dict) or set(item) != {"metric", "period", "value"}:
            raise OpenClawValidationError("invalid evidence item")
        result.append({key: _required_text(item, key) for key in ["metric", "period", "value"]})
    return result


def _ensure_small_json(value: Any) -> None:
    try:
        serialized = json.dumps(value, sort_keys=True)
    except (TypeError, ValueError) as exc:
        raise OpenClawValidationError("metadata must be JSON serializable") from exc
    if len(serialized) > 4096:
        raise OpenClawValidationError("metadata exceeds size limit")


def _stable_json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


def _today_brief_scope(days: int) -> Dict[str, Any]:
    return {
        "scope": "summary",
        "purpose": "today_brief",
        "metric": "core_metrics",
        "granularity": "daily",
        "days": days,
    }


def _format_number(value: float) -> str:
    number = float(value)
    if number.is_integer():
        return str(int(number))
    return str(round(number, 2))


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _usable_personal_baseline(
    baseline: Any, latest_date: Optional[str]
) -> bool:
    if not isinstance(baseline, dict):
        return False
    window = baseline.get("window")
    return bool(
        isinstance(window, dict)
        and isinstance(window.get("start_date"), str)
        and isinstance(window.get("end_date"), str)
        and latest_date
        and window["end_date"] < latest_date
        and isinstance(baseline.get("count"), int)
        and not isinstance(baseline.get("count"), bool)
        and baseline["count"] >= MIN_PERSONAL_BASELINE_COUNT
        and _is_number(baseline.get("mean"))
    )


def _today_brief_low_confidence_reasons(
    quality: Dict[str, Any], baseline_sufficient: bool
) -> List[str]:
    reasons: List[str] = []
    if not baseline_sufficient:
        reasons.append("个人 baseline 数据不足")
    if quality.get("partial_authorization") is True:
        reasons.append("部分健康数据授权未完成")
    missing_days = float(quality.get("missing_days") or 0)
    if missing_days > 0:
        reasons.append("覆盖期缺失 %s 天" % _format_number(missing_days))
    if isinstance(quality.get("low_confidence_reasons"), list):
        for reason in quality["low_confidence_reasons"]:
            if isinstance(reason, str) and reason.strip():
                reasons.append(reason.strip())
    return list(dict.fromkeys(reasons))


def _today_brief_explanation(
    baseline_sufficient: bool, quality_low_confidence: bool, quality: Dict[str, Any]
) -> str:
    base = (
        "这是当前值与个人聚合 baseline 的非诊断性对比；baseline 不包含最新记录日。"
        if baseline_sufficient
        else "个人 baseline 数据不足，因此暂不进行当前值对比；"
        "这是一份基于可用聚合数据的非诊断性低置信度说明。"
    )
    reasons = _today_brief_low_confidence_reasons(quality, baseline_sufficient)
    if not quality_low_confidence and not reasons:
        return base
    return "%s 低置信度原因：%s。" % (base, "；".join(reasons))


def build_controlled_today_brief(context: Dict[str, Any]) -> Dict[str, Any]:
    period = context.get("period") or {}
    daily = context.get("daily_metrics") or []
    latest = daily[-1] if daily else None
    end_date = period.get("end_date") or (latest or {}).get("date") or "数据不足"
    evidence_date = (latest or {}).get("date") or end_date
    evidence_period = "%s..%s" % (evidence_date, evidence_date)
    baselines = {
        item.get("metric"): item
        for item in context.get("personal_baselines") or []
        if isinstance(item, dict)
    }
    available_metrics = [
        metric
        for metric, _ in TODAY_BRIEF_METRICS
        if _is_number((latest or {}).get(metric))
    ]
    baseline_sufficient = bool(available_metrics) and all(
        _usable_personal_baseline(baselines.get(metric), evidence_date)
        for metric in available_metrics
    )
    evidence = []
    if latest:
        for metric, suffix in TODAY_BRIEF_METRICS:
            value = latest.get(metric)
            if _is_number(value):
                evidence.append(
                    {
                        "metric": metric,
                        "period": evidence_period,
                        "value": _format_number(value) + suffix,
                    }
                )
                if baseline_sufficient:
                    baseline = baselines[metric]
                    window = baseline["window"]
                    evidence.append(
                        {
                            "metric": metric,
                            "period": "%s..%s"
                            % (window["start_date"], window["end_date"]),
                            "value": "个人 baseline 均值 %s%s（%s 天）"
                            % (
                                _format_number(baseline["mean"]),
                                suffix,
                                baseline["count"],
                            ),
                        }
                    )
    quality = context.get("data_quality") or {}
    quality_low_confidence = (
        latest is None
        or quality.get("partial_authorization") is True
        or float(quality.get("missing_days") or 0) > 0
        or bool(quality.get("low_confidence_reasons"))
    )
    low_confidence = quality_low_confidence or not baseline_sufficient
    observation = "当前聚合 context 暂无可用日数据。"
    if latest:
        steps = (
            _format_number(latest["steps"])
            if _is_number(latest.get("steps"))
            else "未记录"
        )
        sleep = (
            _format_number(latest["sleep_duration_h"])
            if _is_number(latest.get("sleep_duration_h"))
            else "未记录"
        )
        workouts = (
            _format_number(latest["workout_count"])
            if _is_number(latest.get("workout_count"))
            else "未记录"
        )
        if baseline_sufficient:
            steps += " 步"
            sleep += " 小时"
            workouts += " 次运动"
            if "steps" in available_metrics:
                steps += "（个人 baseline 均值 %s）" % _format_number(
                    baselines["steps"]["mean"]
                )
            if "sleep_duration_h" in available_metrics:
                sleep += "（个人 baseline 均值 %s）" % _format_number(
                    baselines["sleep_duration_h"]["mean"]
                )
            if "workout_count" in available_metrics:
                workouts += "（个人 baseline 均值 %s）" % _format_number(
                    baselines["workout_count"]["mean"]
                )
            observation = "最近记录显示 %s、睡眠 %s，并有 %s。" % (
                steps,
                sleep,
                workouts,
            )
        else:
            observation = "最近记录显示 %s 步、睡眠 %s 小时，并有 %s 次运动。" % (
                steps,
                sleep,
                workouts,
            )
    return {
        "title": "Today Brief · %s" % end_date,
        "observation": observation,
        "evidence": evidence,
        "explanation": _today_brief_explanation(
            baseline_sufficient, quality_low_confidence, quality
        ),
        "suggestion": (
            "今天可以按舒适节奏保持日常活动，并继续观察睡眠与恢复趋势。"
            if latest
            else "可先确认同步和授权状态，待有更多数据后再观察趋势。"
        ),
        "confidence": "low" if low_confidence else "medium",
        "feedback_hint": FEEDBACK_HINT,
    }


def _today_brief_report_id(request_id: str) -> str:
    return str(
        uuid.uuid5(
            uuid.NAMESPACE_URL,
            "openhealthagent:today-brief:%s" % request_id,
        )
    )


def _load_report_artifact(
    connection: sqlite3.Connection, report_id: str
) -> Optional[Dict[str, Any]]:
    row = connection.execute(
        """
        SELECT insight_type, title, observation, evidence_json, explanation,
               suggestion, confidence, data_range_json, source_context_hash,
               model_profile, query_scope_json, used_summary_version,
               data_quality_json, created_at
        FROM insights WHERE id = ?
        """,
        (report_id,),
    ).fetchone()
    if row is None:
        return None
    return {
        "report_id": report_id,
        "report_type": row[0],
        "title": row[1],
        "observation": row[2],
        "evidence": json.loads(row[3]),
        "explanation": row[4],
        "suggestion": row[5],
        "confidence": row[6],
        "feedback_hint": FEEDBACK_HINT,
        "data_range": json.loads(row[7]),
        "source_context_hash": row[8],
        "model_profile": row[9],
        "query_scope": json.loads(row[10]),
        "used_summary_version": row[11],
        "data_quality": json.loads(row[12]),
        "context_id": row[8],
        "created_at": row[13],
    }


def _require_matching_report_artifact(
    existing: Dict[str, Any], submitted: Dict[str, Any]
) -> None:
    normalized_existing = dict(existing)
    normalized_submitted = dict(submitted)
    normalized_existing.pop("created_at", None)
    normalized_submitted.pop("created_at", None)
    if normalized_existing != normalized_submitted:
        raise OpenClawConflictError("request_id already has a different report")


def _resolve_existing_report(
    connection: sqlite3.Connection,
    request_id: str,
    report_id: str,
    existing: Dict[str, Any],
    submitted: Dict[str, Any],
) -> Tuple[Dict[str, Any], str]:
    is_event_recovery = _is_event_report_recovery(
        connection, request_id=request_id, report_id=report_id
    )
    try:
        _require_matching_report_artifact(existing, submitted)
    except OpenClawConflictError:
        if not is_event_recovery:
            raise
    status = "already_written" if is_event_recovery else "written"
    return existing, status


def _is_event_report_recovery(
    connection: sqlite3.Connection, request_id: str, report_id: str
) -> bool:
    prefix = "event:"
    if not request_id.startswith(prefix) or len(request_id) == len(prefix):
        return False
    event_id = request_id[len(prefix) :]
    placeholders = ",".join("?" for _ in ALLOWED_EVENT_TYPES)
    row = connection.execute(
        """
        SELECT 1
        FROM event_outbox AS event
        JOIN insights AS report ON report.id = ?
        WHERE event.id = ?
          AND event.event_type IN (%s)
          AND event.status IN ('pending', 'consumed')
          AND report.insight_type = 'today_brief'
          AND report.created_by = ?
          AND report.status = 'active'
        """
        % placeholders,
        (
            report_id,
            event_id,
            *sorted(ALLOWED_EVENT_TYPES),
            ALLOWED_CONSUMER,
        ),
    ).fetchone()
    return row is not None


def _insert_audit(
    connection: sqlite3.Connection,
    actor: str,
    action: str,
    resource_type: str,
    resource_id: Optional[str] = None,
    scope: Optional[Dict[str, Any]] = None,
    metadata: Optional[Dict[str, Any]] = None,
) -> str:
    entry_id = str(uuid.uuid4())
    connection.execute(
        """
        INSERT INTO audit_log(
          id, actor, action, resource_type, resource_id,
          scope_json, metadata_json, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (
            entry_id,
            actor,
            action,
            resource_type,
            resource_id,
            _stable_json(redact_for_log(scope or {})),
            _stable_json(redact_for_log(metadata or {})),
            utc_now_iso(),
        ),
    )
    return entry_id
