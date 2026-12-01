---
evidence_id: fm0-family-contract-2026-12-01
work_packages: [FM0]
checked_at: '2026-12-01T11:54:34+08:00'
code_baseline: 084deee0bfbf5a6d0fd96c3f64e462f03655408c
worktree_state: dirty
change_manifest: docs/evidence/fm0_family_contract_2026_12_01_manifest.json
environment: macOS；codex/family-agent-v1；uv 隔离 Python 3.12 与 requirements-dev.txt
data_class: 文档与内存 SQLite 空 schema，未读取或导入真实健康数据
commands:
  - command: make contract-mirrors
    result: PASS
    exit_code: 0
  - command: make docs-check
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 仅验收 FM0 契约文档，FM1–FM3 尚未实现或运行验证。
  - 公网 Relay 未切换，候选路径的真机网络、持久化、CPU 和费用门禁尚未运行。
---

# FM0 家庭仓库与 Personal Agent 文档验收

新增 [ADR 0009](../decisions/0009-family-single-db-and-personal-agent-v1.md)、[家庭仓库与 Personal Agent 契约](/contracts/family_warehouse_and_agent_v1.md)及字节一致镜像、[免费中转备选](../deployment/free_relay_options_2026.md)。同步更新状态、文档导航、架构地图和登记清单。[变更及 SHA-256](fm0_family_contract_2026_12_01_manifest.json)不含报告与清单自身。

23 对镜像通过，文档检查覆盖链接、分类、状态和完成证据，检查器 33 个用例以及既有 P0 和 P6 检查通过，Git 差异无空白错误。契约列出的 5 张新增表可在内存 SQLite 建表。人工核对了旧数据主成员归属、Mac 对设备公钥的签名授权、A2 释放、成员 Token 范围以及 Webhook 元数据投影。

FM0 文档验收通过。未运行迁移、配对、Agent 协议、签名真机或远端平台验证。未执行部署、模型调用、HealthKit 写入、Git 提交或推送。后续执行状态见 [STATUS](../STATUS.md)。
