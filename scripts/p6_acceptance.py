#!/usr/bin/env python3
"""Static P6 privacy and release-gate acceptance checks."""

from __future__ import annotations

from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PUBLIC_RELEASE_RED_LINES = (
    "HealthKit 权限文案已确认",
    "本地删除路径已确认",
    "OpenClaw tool allowlist 已确认",
    "cloud mode 不在 MVP 内或默认关闭",
    "健康数据不进入外部 telemetry",
    "insight 不做诊断、用药或紧急判断",
    "raw data 不被推给 OpenClaw",
    "日志与报告不泄露过多敏感数据",
    "备份 / 恢复未被误标为已支持",
    "Event Bus / 多用户 / 云端 SaaS 未被误纳入 MVP",
)


def require_text(relative: str, snippets) -> None:
    path = ROOT / relative
    if not path.is_file():
        raise AssertionError(f"missing P6 artifact: {relative}")
    text = path.read_text(encoding="utf-8")
    for snippet in snippets:
        if snippet not in text:
            raise AssertionError(f"{relative} is missing required P6 gate text")


def main() -> None:
    require_text(
        "docs/p6_local_runbook.md",
        [
            "Internal Alpha dev/plaintext 技术预览",
            "health.db-wal",
            "audit_log",
            "不代表所有被拒 HTTP",
            "Keychain",
        ],
    )
    require_text(
        "docs/p6_privacy_security_app_review_draft.md",
        [
            "默认不启用云同步",
            "不提供诊断、用药、治疗或紧急判断",
            "不构成 App Store 提交承诺",
            "PrivacyInfo.xcprivacy",
            "Required Reason API",
            "第三方 SDK 清单",
            "隐私政策 URL",
            "App Privacy",
            "提交前材料状态仍为 **NOT READY**",
        ],
    )
    require_text(
        "docs/p6_e2e_report.md",
        ["2026-07-13", "本轮真机测试", "不能替代本轮 release gate"],
    )
    require_text(
        "docs/p6_release_gate_checklist.md",
        [
            "Private Beta readiness",
            "SQLCipher",
            "NOT READY — 禁止标记 public release",
            "待人工确认",
            *PUBLIC_RELEASE_RED_LINES,
        ],
    )
    require_text(
        "docs/p6_acceptance_checklist.md",
        ["唯一验收依据", "P6 自动化验收条件已满足", "public release gate 未满足"],
    )
    require_text(
        "scripts/run_p6_local.sh",
        ["127.0.0.1", "dev/plaintext", "replace-*", 'cd "$ROOT"'],
    )
    require_text(
        ".env.example",
        [
            "HEALTH_SERVER_DB_PATH=./var/p6/health.db",
            "HEALTH_SERVER_INBOX_DIR=inbox",
        ],
    )
    print("P6 acceptance checks passed")


if __name__ == "__main__":
    main()
