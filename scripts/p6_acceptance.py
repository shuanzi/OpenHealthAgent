#!/usr/bin/env python3
"""Static P6 privacy and release-gate acceptance checks."""

from __future__ import annotations

import re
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
PRIVATE_BETA_BLOCKERS = (
    "SQLCipher driver/生产加密本地库尚未实现；`sqlcipher` 配置当前会 fail closed，不能以 dev/plaintext 替代。",
    "current signed build 真机验证尚未完成：本机缺少 Development Team/签名 identity，当前 P6 commit 未重新签名安装。2026-07-14 使用既有已安装 HealthBridge 完成 LAN 配对、四批 ingest 与 worker offline recovery 的链路 smoke，但未重新执行网络断开/切换，不能替代此 gate。",
    "iOS 一键删除/Keychain 清理 UX 与删除验证尚未闭合。",
    "Privacy/App Review 草案尚未由发布负责人和法务复核。",
)
PUBLIC_RELEASE_HEADING = "## Public release gate"
PUBLIC_RELEASE_NOT_READY = "结论：**NOT READY — 禁止标记 public release**。"


def require_text(relative: str, snippets) -> None:
    path = ROOT / relative
    if not path.is_file():
        raise AssertionError(f"missing P6 artifact: {relative}")
    text = path.read_text(encoding="utf-8")
    for snippet in snippets:
        if snippet not in text:
            raise AssertionError(f"{relative} is missing required P6 gate text")


def require_private_beta_not_ready(relative: str) -> None:
    path = ROOT / relative
    if not path.is_file():
        raise AssertionError(f"missing P6 artifact: {relative}")
    text = path.read_text(encoding="utf-8")
    heading = "## Private Beta readiness"
    if text.count(heading) != 1:
        raise AssertionError("Private Beta gate must contain exactly one canonical section")
    if "private beta ready" in text.replace("*", "").casefold():
        raise AssertionError("Private Beta gate must not declare READY anywhere")
    section = text.split(heading, 1)[1].split("\n## ", 1)[0]
    lines = [line.strip() for line in section.splitlines() if line.strip()]
    expected_lines = [
        "结论：**NOT READY**。",
        *(f"- [ ] {blocker}" for blocker in PRIVATE_BETA_BLOCKERS),
    ]
    if lines != expected_lines:
        raise AssertionError(
            "Private Beta gate must contain only the exact NOT READY conclusion "
            "and complete unchecked blockers"
        )


def require_public_release_not_ready(relative: str) -> None:
    path = ROOT / relative
    if not path.is_file():
        raise AssertionError(f"missing P6 artifact: {relative}")
    text = path.read_text(encoding="utf-8")
    if text.count(PUBLIC_RELEASE_HEADING) != 1:
        raise AssertionError("Public release gate must contain exactly one canonical section")
    if text.count(PUBLIC_RELEASE_NOT_READY) != 1:
        raise AssertionError(
            "Public release gate must contain exactly one canonical NOT READY conclusion"
        )
    plain_text = text.translate(str.maketrans("", "", "*_`")).casefold()
    if "public release ready" in plain_text or "公开发布 ready" in plain_text:
        raise AssertionError("Public release gate must not declare READY anywhere")
    section = text.split(PUBLIC_RELEASE_HEADING, 1)[1].split("\n## ", 1)[0]
    lines = [line.strip() for line in section.splitlines() if line.strip()]
    if not lines or lines[0] != PUBLIC_RELEASE_NOT_READY:
        raise AssertionError(
            "Public release canonical section must start with the exact NOT READY conclusion"
        )
    conclusion_lines = [line for line in lines if line.startswith("结论")]
    if conclusion_lines != [PUBLIC_RELEASE_NOT_READY]:
        raise AssertionError(
            "Public release canonical section must contain only its exact NOT READY "
            "conclusion line"
        )
    plain_section = section.translate(str.maketrans("", "", "*_`"))
    plain_section_without_not_ready = re.sub(
        r"\bNOT\s+READY\b", "", plain_section, flags=re.IGNORECASE
    )
    if re.search(r"\bREADY\b", plain_section_without_not_ready, re.IGNORECASE):
        raise AssertionError(
            "Public release canonical section must not contain an independent READY token"
        )


def main() -> None:
    require_text(
        "docs/p6_local_runbook.md",
        [
            "Internal Alpha dev/plaintext 技术预览",
            "health.db-wal",
            "audit_log",
            "Ingest 计数不包含被拒 HTTP 或未完成 batch",
            "不代表 freshness 或持续连接",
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
            "SQLCipher",
            "NOT READY — 禁止标记 public release",
            "待人工确认",
            *PUBLIC_RELEASE_RED_LINES,
        ],
    )
    require_private_beta_not_ready("docs/p6_release_gate_checklist.md")
    require_public_release_not_ready("docs/p6_release_gate_checklist.md")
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
