from __future__ import annotations

import json
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

from .database import connect, utc_now_iso
from .logging import redact_for_log


class AuditRepository:
    def __init__(self, db_path: Path) -> None:
        self.db_path = Path(db_path)

    def write(
        self,
        actor: str,
        action: str,
        resource_type: str,
        resource_id: Optional[str] = None,
        scope: Optional[Dict[str, Any]] = None,
        metadata: Optional[Dict[str, Any]] = None,
    ) -> str:
        entry_id = str(uuid.uuid4())
        scope_json = json.dumps(redact_for_log(scope or {}), sort_keys=True)
        metadata_json = json.dumps(redact_for_log(metadata or {}), sort_keys=True)
        with connect(self.db_path) as connection:
            connection.execute(
                """
                INSERT INTO audit_log(
                  id, actor, action, resource_type, resource_id,
                  scope_json, metadata_json, created_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    entry_id,
                    actor,
                    action,
                    resource_type,
                    resource_id,
                    scope_json,
                    metadata_json,
                    utc_now_iso(),
                ),
            )
        return entry_id
