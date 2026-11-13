---
evidence_id: rm5-queued-audit-review-2026-11-13
work_packages: [RM3, RM5]
checked_at: 2026-11-13
code_baseline: 9d0bcef7fca0abd5760d3fa387a30a9b40eb1102
worktree_state: dirty
change_manifest: rm5_queued_audit_review_manifest.json
environment: macOS, isolated Python 3.12.13 with SQLCipher test dependencies
data_class: synthetic, zero model calls
commands:
  - command: PYTHONPATH=services/health-server python -m pytest -q -c /dev/null --noconftest --collect-only scripts/mac_processor_tests
    result: PASS, 71 tests collected; collection only
    exit_code: 0
  - command: PYTHONPATH=services/health-server python -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests/test_evidence.py
    result: PASS, 9 evidence tests
    exit_code: 0
  - command: PYTHONPATH=scripts:services/health-server python -m pytest -q scripts/mac_processor_tests/test_evidence.py scripts/test_rm5_iphone_core.py scripts/test_rm_core_session.py
    result: PASS, 48 tests and 21 subtests
    exit_code: 0
  - command: make docs-check; git diff --check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - This correction changes only test import discovery; it adds no physical iPhone or remote acceptance evidence.
  - Exception/recovery acceptance stays deferred; RM3/RM4/RM5 remain PARTIAL.
---

# PR #37 专项测试入口修复

独立只读 subagent 审查 `9d0bcef` 时发现：新增 `test_evidence.py` 依赖 `scripts` 下的取证模块，但[既有 RM3 命令](../deployment/relay_mac_processor.md)只设置 `PYTHONPATH=services/health-server`，单独运行专项时收集失败。此前聚焦组合命令包含 `scripts`，掩盖了该入口差异。

局部修复为测试模块按自身路径加入脚本目录，不修改既有运行命令、App、服务或取证工具。修复后保留原搜索路径的整个专项目录可收集 71 项；单独执行新增取证文件的 9 项及原聚焦组合 48 项/21 子项均通过。收集通过不算业务验收通过，未用它更新异常恢复矩阵。

[原生正常闭环和独立审计 CLI 结果](rm5_queued_audit_native.md)保留原范围；业务源码未变，不重跑 Keychain、设备或远端。原验收和 manifest 不改写，本报告单独记录测试入口补丁及复验。实体 iPhone 待上传截图、同批次 HTTPS 后台审计和完整 XCTest 仍待新窗口确认；本次没有 Railway 动作。
