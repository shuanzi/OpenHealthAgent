---
evidence_id: PR60-63-DOCS-CONSOLIDATION-2026-12-09
work_packages:
- P0P1-INSIGHTS-MEMORY
- FM-AGENT-SCHEDULE
checked_at: "2026-12-09"
code_baseline: 5228e8dae915235f2ab1dfbf5057b7af39325512
worktree_state: dirty
environment: local-macos-doc-consolidation
data_class: synthetic-and-metadata-only
commands:
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
  result: PASS
  exit_code: 0
  summary: '合同/fixture 镜像通过: 25 对'
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
  result: PASS
  exit_code: 0
  summary: '文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包'
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
  result: PASS
  exit_code: 0
  summary: '提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md'
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
  result: PASS
  exit_code: 0
  summary: 33 passed in 0.14s
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
  result: PASS
  exit_code: 0
  summary: P0 acceptance smoke passed
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
  result: PASS
  exit_code: 0
  summary: P6 acceptance checks passed
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' PYTHONPATH=scripts $VENV_PY -m pytest scripts/test_p5_acceptance.py -q
  result: PASS
  exit_code: 0
  summary: 66 passed in 2.09s
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' PYTHONPATH=services/health-server $VENV_PY -m pytest services/health-server/tests/test_agent_daily_schedule.py
    services/health-server/tests/test_weekly_review_context.py services/health-server/tests/test_p0_p1_agent_mcp_cli.py -q
  result: PASS
  exit_code: 0
  summary: 238 passed, 1 warning in 59.88s
  verification_round: initial
- command: git diff --check
  result: PASS
  exit_code: 0
  summary: 无输出；未发现空白错误。
  verification_round: initial
- command: git status --short
  result: PASS
  exit_code: 0
  summary: ?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
  verification_round: initial
- command: $VENV_PY -c "import hashlib,json; from pathlib import Path; m=json.loads(Path('docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json').read_text());
    mismatches=[x['path'] for x in m['files'] if hashlib.sha256(Path(x['path']).read_bytes()).hexdigest()!=x['sha256']]; print(str(len(m['files']))+'/23 SHA-256 verified;
    mismatches='+repr(mismatches)); raise SystemExit(0 if len(m['files'])==23 and not mismatches else 1)"
  result: PASS
  exit_code: 0
  summary: 23/23 SHA-256 verified; mismatches=[]
  verification_round: initial
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: '合同/fixture 镜像通过: 25 对'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: '文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: '提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: 33 passed in 0.12s
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: P0 acceptance smoke passed
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: P6 acceptance checks passed
- command: git diff --check
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: 无输出；未发现空白错误。
- command: git status --short
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: ?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
- command: '$VENV_PY -c ''from pathlib import Path; s=Path(''\''''docs/evidence/pr60_63_docs_consolidation_2026_12_09.md''\'''').read_text(); markers=(chr(47)+''\''''Users''\''''+chr(47),chr(47)+''\''''tmp''\''''+chr(47),''\''''scr''\''''+''\''''atch/''\'''',''\''''venv''\''''+''\''''312''\'''');
    hits=[i+1 for i,x in enumerate(markers) if x in s]; print(''\''''Evidence path redaction: ''\''''+(''\''''PASS (0 matches)''\'''' if not hits else ''\''''FAIL
    ''\''''+repr(hits))); raise SystemExit(bool(hits))'''
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: 'Evidence path redaction: PASS (0 matches)'
- command: $VENV_PY -c "import hashlib,json; from pathlib import Path; m=json.loads(Path('docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json').read_text());
    mismatches=[x['path'] for x in m['files'] if hashlib.sha256(Path(x['path']).read_bytes()).hexdigest()!=x['sha256']]; print(str(len(m['files']))+'/23 SHA-256 verified;
    mismatches='+repr(mismatches)); raise SystemExit(0 if len(m['files'])==23 and not mismatches else 1)"
  result: PASS
  exit_code: 0
  verification_round: R2
  summary: 23/23 SHA-256 verified; mismatches=[]
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: '合同/fixture 镜像通过: 25 对'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: '文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: '提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md'
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: 33 passed in 0.18s
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: P0 acceptance smoke passed
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: P6 acceptance checks passed
- command: git diff --check
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: 无输出；零空白错误。
- command: git status --short
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: ?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
- command: '$VENV_PY -c "from pathlib import Path; import hashlib,json; m=json.loads(Path(''docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json'').read_text());
    bad=[x[''path''] for x in m[''files''] if hashlib.sha256(Path(x[''path'']).read_bytes()).hexdigest()!=x[''sha256'']]; s=Path(''docs/evidence/pr60_63_docs_consolidation_2026_12_09.md'').read_text();
    markers=(chr(47)+''Users''+chr(47),chr(47)+''tmp''+chr(47),''scr''+''atch/'',''venv''+''312''); hits=[i+1 for i,x in enumerate(markers) if x in s]; print(str(len(m[''files'']))+''/23
    SHA-256 verified; mismatches=''+repr(bad)); print(''Evidence path redaction: ''+(''PASS (0 matches)'' if not hits else ''FAIL ''+repr(hits))); raise SystemExit(bool(bad
    or hits or len(m[''files''])!=23))"'
  result: PASS
  exit_code: 0
  verification_round: R3
  summary: 'Evidence path redaction: PASS (0 matches)'
result: PARTIAL
limitations:
- scripts/p5_acceptance.py 本轮退出 1，仍有 12 条 post-P6 静态规则未对齐项；本 PR 未放宽规则。
- 未运行全量 make test、health-server 全套、iOS XCTest、Mac Swift 或 Relay Swift 测试；本轮仅运行下列确定性检查与三份后端聚焦测试。
- '未连接 macmini-m1/Hermes/实体 iPhone 做本轮实时现场复测；完整多槽位部署、Hermes 原生验签、真实渠道触达及 PR #63 真机迁移/启动长期观察仍待闭环。'
- '未在 Python 3.14 解释器实跑；PR #61 本轮通过现有 Python 3.12 CLI/MCP 参数构造回归，不能扩展为全栈兼容结论。'
- 既往 PARTIAL/NOT_OBSERVED/NOT_VERIFIED/NOT READY 边界保留，本轮不重写历史报告或升级发布结论。
change_manifest: docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
---

# PR #60–#63 文档收口与本地复核

本轮文档一致性整理与下列本地自动化检查通过，源码基线为 `5228e8dae915235f2ab1dfbf5057b7af39325512`。两个工作包继续为 `ACCEPTED / IN_PROGRESS / PARTIAL`；调度受理、归档和个人渠道送达分别验收，本文不把代码合入或 HTTP 2xx 当作现场完成。

## 合入基线

本轮在指定 worktree 读取 `git branch --show-current`、`git rev-parse HEAD` 与 `git log -5 --format='%H %s' --first-parent`，分支为 `docs/align-artifacts-pr60-63`，HEAD 为下表 PR #63 提交。未 fetch 或写入主仓库，本表证明本地提交链，不声称独立核对了 GitHub 或宿主部署。

| PR | 精确 merge commit | 已合入能力 |
| --- | --- | --- |
| #59 | `054e4917db73e0d407f16a47b26873a170821a46` | 洞察、长寿、Markdown 记忆与此前 iOS 同步修复，作为本轮前置基线 |
| #60 | `d292436c8730dfb2ea1f8e4ce0671fec69c7ce2a` | 服务端索引/批聚合、Mac 九导航分页/精准刷新、ADR 0011 调度后端/两表四接口、Mac 配置卡与 Standard/OHA 双签名 |
| #61 | `6a163d5c685cd28479d557c05a272dbc12b04541` | CLI Python 3.14 BooleanOptionalAction 参数构造兼容 |
| #62 | `02c8164a2abb9818f5dc8a2832910567eb6daade` | weekly_review 共用计算核心、周复盘 MCP/CLI、桌面 12 周趋势与安全 Markdown |
| #63 | `5228e8dae915235f2ab1dfbf5057b7af39325512` | iOS 受保护 SQLite、保字节流式迁移、严格 ASCII 时间戳与异步启动/保护事件，P5 系统 SQLite3 例外 |

源码入口已读回：[family_schema.py](../../services/health-server/health_server/family_schema.py)、[mac_family_admin.py](../../services/health-server/health_server/mac_family_admin.py)、[mac_desktop_read.py](../../services/health-server/health_server/mac_desktop_read.py)。本轮两份前置只读调研用于定位，所有本轮执行结果以下文实录为准，不引用其旧测试数字充当本次结果。

## 对齐范围与变更

- 顶层与治理 8 份：更新 [STATUS](../STATUS.md) 基线与两个工作包，收敛 AGENTS 的动态进度副本，补齐架构、ADR 0010/0011、入口、假设与长期范围说明；其他历史工作包行逐字保留。
- 正式契约与镜像 8 份：根文件先修订，再精确拷贝到 task package。补齐 13 默认/22 样本/23 趋势指标边界、实验创建/重新激活与训练响应字段、记忆作用域、MCP 完整发现注册表及两项物理/投影差异；定时契约仅修改开头的交付定位句。
- 组件与手册 6 份：说明九导航/分页/调度卡/12 周趋势/安全 Markdown，iOS SQLite/异步准备壳与锁屏恢复，RelayPhone 职责与长连接 Broker；纠正家庭管控为 `⌘9`，补齐 Webhook 双签名、ignored 语义和触发归档关联。
- Catalog 1 份：登记两条镜像及本报告，扩充服务端/iOS 影响路径并新增 Mac、Agent Skill、RelaySecurity、P5 scanner 和决策五组规则。所有 review 路径由 docs_check 验证存在。
- R2 精准修订：区分 Mac 默认关闭的记忆读写开关与 API 省略 scopes 的默认集合；明确显式列表不补权、profile 的 read:l1 前置、日志更正前自动同步/补建及同步后 404；补齐 end/试运行即时入队与 4096 字节 ignored 例外，并纠正 PhoneResultStore/PhoneOutbox 职责。服务端回归导航以真实文件 `test_p0_p1_desktop_routes.py`、`test_insights_engine.py`、`test_markdown_memory_store.py` 替换错误名称，全部 11 个入口已逐个核对存在。
- 新证据 2 份：本报告与 [manifest](pr60_63_docs_consolidation_manifest_2026_12_09.json)。manifest 仅保存上述 23 个修改文件的最终字节 SHA-256；报告和 manifest 自身均不自哈希。

## 本轮实际运行记录

所有命令从指定 worktree 根目录执行，使用已安装 `requirements-dev.txt` 与 SQLCipher 依赖的本地 Python 3.12 虚拟环境，统一记作 `$VENV_PY`。解释器路径和 pytest warning 中的工作树路径已分别脱敏为环境变量与 `<worktree>` 占位符；退出码、通过数、耗时和失败摘要保持实测值。Python 检查设置 `PYTHONDONTWRITEBYTECODE=1`，pytest 设置 `PYTEST_ADDOPTS='-p no:cacheprovider'`，避免生成源码缓存或 pytest 缓存；这些参数不修改测试断言或跳过用例。以下为首次交付的真实退出码与输出（仅本机路径已脱敏）；R2 文档修复的重新执行记录另列于文末。命令表仅将退出码为 0 的项登记到 front matter 的 commands，失败项另列。

### 镜像校验

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
```

退出码：`0`。完整输出：

```text
合同/fixture 镜像通过: 25 对
```

### 全量文档校验

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
```

退出码：`0`。完整输出：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
```

### 影响规则提醒

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
```

退出码：`0`。完整输出：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
提示核对: ARCHITECTURE.md、services/health-server/README.md、docs/railway_technical_design.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、contracts/local_desktop_read_v2.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: apps/ios-healthbridge/README.md、docs/p6_release_gate_checklist.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md
提示核对: apps/macos-openhealth/README.md、contracts/local_desktop_read_v2.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: packages/openhealth-agent-skill/README.md、packages/openhealth-agent-skill/SKILL.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/markdown_memory_spec_v1.md
提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md
```

### 文档检查器回归

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
```

退出码：`0`。完整输出：

```text
.................................                                        [100%]
33 passed in 0.14s
```

### P0 静态门禁

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
```

退出码：`0`。完整输出：

```text
P0 acceptance smoke passed
```

### P6 静态门禁

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
```

退出码：`0`。完整输出：

```text
P6 acceptance checks passed
```

### P5 scanner 回归

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' PYTHONPATH=scripts $VENV_PY -m pytest scripts/test_p5_acceptance.py -q
```

退出码：`0`。完整输出：

```text
..................................................................       [100%]
66 passed in 2.09s
```

### 调度、周复盘与 CLI/MCP 聚焦回归

命令：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' PYTHONPATH=services/health-server $VENV_PY -m pytest services/health-server/tests/test_agent_daily_schedule.py services/health-server/tests/test_weekly_review_context.py services/health-server/tests/test_p0_p1_agent_mcp_cli.py -q
```

退出码：`0`。完整输出：

```text
........................................................................ [ 30%]
........................................................................ [ 60%]
........................................................................ [ 90%]
......................                                                   [100%]
=============================== warnings summary ===============================
services/health-server/tests/test_fm1_family_warehouse.py:18
  <worktree>/services/health-server/tests/test_fm1_family_warehouse.py:18: StarletteDeprecationWarning: Using `httpx` with `starlette.testclient` is deprecated; install `httpx2` instead.
    from starlette.testclient import TestClient

-- Docs: https://docs.pytest.org/en/stable/how-to/capture-warnings.html
238 passed, 1 warning in 59.88s
```

### 空白检查

命令：

```bash
git diff --check
```

退出码：`0`。完整输出：

```text
（无输出）
```

### 工作树文件集合

命令：

```bash
git status --short
```

退出码：`0`。完整输出：

```text
 M AGENTS.md
 M ARCHITECTURE.md
 M ASSUMPTIONS.md
 M README.md
 M apps/ios-healthbridge/README.md
 M apps/macos-openhealth/README.md
 M contracts/agent_daily_schedule_v1.md
 M contracts/family_warehouse_and_agent_v1.md
 M contracts/insights_longevity_and_memory_v1.md
 M contracts/local_desktop_read_v2.md
 M docs/README.md
 M docs/STATUS.md
 M docs/catalog.yaml
 M docs/decision_links.md
 M docs/deployment/family_warehouse_and_agent_runbook.md
 M docs/scope_guardrails.md
 M mvp_task_package/contracts/agent_daily_schedule_v1.md
 M mvp_task_package/contracts/family_warehouse_and_agent_v1.md
 M mvp_task_package/contracts/insights_longevity_and_memory_v1.md
 M mvp_task_package/contracts/local_desktop_read_v2.md
 M packages/openhealth-agent-skill/README.md
 M packages/relay-security/README.md
 M services/health-server/README.md
?? docs/evidence/pr60_63_docs_consolidation_2026_12_09.md
?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
```

### manifest 逐项 SHA-256

命令：

```bash
$VENV_PY -c "import hashlib,json; from pathlib import Path; m=json.loads(Path('docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json').read_text()); mismatches=[x['path'] for x in m['files'] if hashlib.sha256(Path(x['path']).read_bytes()).hexdigest()!=x['sha256']]; print(str(len(m['files']))+'/23 SHA-256 verified; mismatches='+repr(mismatches)); raise SystemExit(0 if len(m['files'])==23 and not mismatches else 1)"
```

退出码：`0`。完整输出：

```text
23/23 SHA-256 verified; mismatches=[]
```

## 失败项与三项后续工程待办

1. **P5 静态漂移**：scanner 回归 66 项通过，表示检查器原有拒绝/允许行为未被本轮改变；scanner 本体对当前已合入业务源码仍有 12 条发现。Combine、AppIntents、AVFoundation/CoreImage、RelayPhone/RelaySecurity import 与 `mindfulSession` 等 post-P6 扩充尚未纳入精确规则。后续工程 PR 应按已批准范围对齐并保留第三方依赖/健康写入禁令，本 PR 不修改 scanner 或测试以求通过。
2. **调度审计可见性**：`mac_schedules.py` 已向 `audit_log` 写入 `family.agent_schedule.write` 与 `agent.schedule.queued`，当前 `mac_desktop_read.py:AUDIT_ACTIONS` 未包含它们；落盘与桌面白名单投影有差异，留待工程 PR 补齐，不将桌面不可见说成未记录。
3. **Webhook 物理 DDL**：`family_schema.py:82` 的 `member_webhooks.created_at` 为可空 `TEXT`，家庭契约要求 `NOT NULL`；服务端创建始终填 UTC RFC 3339 不消除该约束差异。契约保留目标并透明注明实现，后续 schema 整理对齐。

P5 本体的本轮失败实录（不列入成功 commands）：

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p5_acceptance.py
```

退出码：`1`。完整输出：

```text
P5 acceptance failed:
- HealthBridge/App/HealthBridgeApp.swift:3: unknown production framework import
- HealthBridge/HealthKit/HealthDataCatalog.swift:114: HealthKit identifier cannot be proven allowlisted
- HealthBridge/HealthKit/HealthDataCatalog.swift:157: HealthKit identifier outside frozen core
- HealthBridge/HealthKit/HealthDataCatalog.swift:36: HealthKit identifier outside frozen core
- HealthBridge/HealthKit/HealthKitReader.swift:4: unknown production framework import
- HealthBridge/HealthKit/HealthKitReader.swift:5: unknown production framework import
- HealthBridge/HealthKit/HealthStoreAdapter.swift:283: HealthKit identifier outside frozen core
- HealthBridge/Intents/SyncHealthDataIntent.swift:1: unknown production framework import
- HealthBridge/UI/FamilyPairingView.swift:1: unknown production framework import
- HealthBridge/UI/FamilyPairingView.swift:2: unknown production framework import
- HealthBridge/UI/FamilyPairingView.swift:3: unknown production framework import
- HealthBridge/UI/FamilyPairingView.swift:4: unknown production framework import
```

## 未覆盖边界与禁止范围确认

本轮没有运行全量 iOS XCTest、Mac/Relay Swift 套件，也没有连接 `macmini-m1`、Hermes 或实体 iPhone；未执行全量 `make test` 或整套后端回归。PR #63 的真实升级迁移、长期冷启动/锁屏恢复，PR #60/#62 的完整多槽位运行、Hermes 原生验签/持久去重、真实归档及个人渠道送达仍需现场闭环。Python 3.14 实机、iOS 27 SDK/真机和真实大数据性能也不在本轮验证范围。238 项后端聚焦回归只有一条 Starlette/httpx 弃用提示，未跳过或放宽测试。

既往真实自然零值 `NOT_OBSERVED`、旧窗口 `NOT_VERIFIED`、整包 `PARTIAL` 与 P6 `NOT READY` 均保持历史范围。旧 PR #59 记录中的会话临时材料没有被改写或续用为本报告持续证据源。

最终 `git status --short` 仅有白名单 25 个文件（23 改 + 2 新），manifest 的 23/23 字节哈希已实核一致；额外范围检查确认历史 ASSUMPTIONS 分段和其余工作包行原文不变，P0 锁定文字保留。零业务源码、测试、Makefile 或校验脚本修改，零历史决策/阶段材料/证据篡改，零易失临时路径引用；未 commit、未 push、未部署、未发送外部业务通知。

## R2 审查修复与重新核验

以下九项是 R1 退回问题的文档修复记录，已逐项读回指定源码；修复完成仍须独立 Reviewer 复审，不以 Worker 自核替代审查。仅对相关 8 份文档/契约（含 2 份镜像）、本报告与 manifest 作 R2 修改，其余首次交付文件保持原字节。

| R1 项 | 修订与源码依据 |
| --- | --- |
| Blocker-1 | runbook 区分 Mac 卡片默认关闭 memory:read/write、显式 scopes 与 API 省略 scopes 默认；依据 FamilyControlView:243–245,595–600,639–652、DesktopAdminClient:169–175、mac_family_admin:1006–1014。Mac 自身仍按 can_write_records=false 默认请求，省略 scopes 也不会绕过该开关。 |
| Blocker-2 | 洞察契约及镜像明确更正前当日 HealthKit 自动日志同步，符合条件时先补建再写 mac_correction，仅同步后仍不存在才 404；依据 mac_family_admin:470–487、summary:96–125。自动补建新日期还要求同标签有活跃实验；非活跃标签仅维护已有自动日志。 |
| Blocker-3 | 服务端 README 改列 test_p0_p1_desktop_routes.py、test_insights_engine.py、test_markdown_memory_store.py，所列全部 11 份测试文件已逐个确认存在。 |
| Major-1 | 家庭契约及镜像限定省略 scopes 才用默认集合；显式列表不自动补记忆权限，各开关决定允许集合，不合法声明为 400；依据 mac_family_admin:1006–1014、洞察契约的省略条件。 |
| Major-2 | 家庭契约、镜像及架构说明 profile 需 read:l1，仅 memory:write 的最小 Token 直接 GET /agent/v1/profile 返回 HTTP 403；经 Streamable HTTP MCP tools/call 调 get_member_profile 返回 HTTP 200、result.isError=true、内容为 {"error":"forbidden"}，业务层 403 用于内部判定与脱敏审计；发现全集与实际业务验权分开。依据 mcp_server:53–55,149–159、mac_agent_api:438–449、test_p0_p1_desktop_routes:343–354。 |
| Major-3 | runbook 明确常规候选等待 120 秒，end 兜底与 manual_test 即时冻结入队；依据定时契约 §3/§5.4、mac_schedules:403–408,578–592。 |
| Major-4 | runbook 与架构明确完整 UTF-8 JSON 对象须在 4096 字节内且 status=ignored 才 failed/receiver_ignored 不重试；超限或非完整 JSON 的 2xx 记 delivered。依据定时契约 §4、mac_webhooks:330–345,401–407。 |
| Major-5 | Relay README 区分 PhoneResultStore 最小 A2/密文缓存与 PhoneOutbox 调用 RelayResultEnvelope.open 的实际验签解密；依据 PhoneResultStore:22–24,40–43,117–123、PhoneOutbox:1070,1112。 |
| Major-6 | front matter 与全部实录统一使用 $VENV_PY、pytest warning 用 <worktree> 路径占位；只脱敏本机路径，原退出码、通过数、耗时与真实失败摘要不变。 |

四项 Record 继续登记：历史 Mermaid 配对图以 UI 到 Relay 箭头概述管理动作，实际 admin 签名由本机管理端/Owner Keychain Broker 执行，图示未在本轮改画；P5 的 12 条静态漂移、两项调度审计动作投影缺口与 Webhook created_at 可空 DDL 差异继续保留前文登记。没有修改这些实现、历史图示边界或冻结材料。

下列为 R2 实际重新执行的命令和退出码；首次交付的 66 项 P5 回归与 238 项后端聚焦结果保留其原执行轮次，本次 R2 未重跑它们。全部命令均在同一 Python 3.12 环境执行，路径脱敏记法同上。

### R2 mirrors

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
合同/fixture 镜像通过: 25 对
```

### R2 docs

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
```

### R2 docs_changed

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
提示核对: ARCHITECTURE.md、services/health-server/README.md、docs/railway_technical_design.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、contracts/local_desktop_read_v2.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: apps/ios-healthbridge/README.md、docs/p6_release_gate_checklist.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md
提示核对: apps/macos-openhealth/README.md、contracts/local_desktop_read_v2.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: packages/openhealth-agent-skill/README.md、packages/openhealth-agent-skill/SKILL.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/markdown_memory_spec_v1.md
提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md
```

### R2 docs_tests

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
.................................                                        [100%]
33 passed in 0.12s
```

### R2 p0

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
P0 acceptance smoke passed
```

### R2 p6

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
P6 acceptance checks passed
```

### R2 diff_check

```bash
git diff --check
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
（无输出）
```

### R2 status

```bash
git status --short
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
 M AGENTS.md
 M ARCHITECTURE.md
 M ASSUMPTIONS.md
 M README.md
 M apps/ios-healthbridge/README.md
 M apps/macos-openhealth/README.md
 M contracts/agent_daily_schedule_v1.md
 M contracts/family_warehouse_and_agent_v1.md
 M contracts/insights_longevity_and_memory_v1.md
 M contracts/local_desktop_read_v2.md
 M docs/README.md
 M docs/STATUS.md
 M docs/catalog.yaml
 M docs/decision_links.md
 M docs/deployment/family_warehouse_and_agent_runbook.md
 M docs/scope_guardrails.md
 M mvp_task_package/contracts/agent_daily_schedule_v1.md
 M mvp_task_package/contracts/family_warehouse_and_agent_v1.md
 M mvp_task_package/contracts/insights_longevity_and_memory_v1.md
 M mvp_task_package/contracts/local_desktop_read_v2.md
 M packages/openhealth-agent-skill/README.md
 M packages/relay-security/README.md
 M services/health-server/README.md
?? docs/evidence/pr60_63_docs_consolidation_2026_12_09.md
?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
```

### R2 哈希辅助命令首次失败（已修正）

首次辅助调用引用了未保留的会话变量，传入 `undefined` 而产生 NameError；该失败不是仓库校验结论。改用下列自包含命令后 23/23 全部匹配。

```bash
$VENV_PY -c "undefined"
```

退出码：`1`。输出（仅本机路径脱敏）：

```text
Traceback (most recent call last):
  File "<string>", line 1, in <module>
NameError: name 'undefined' is not defined
```

### R2 redaction

```bash
$VENV_PY -c 'from pathlib import Path; s=Path('\''docs/evidence/pr60_63_docs_consolidation_2026_12_09.md'\'').read_text(); markers=(chr(47)+'\''Users'\''+chr(47),chr(47)+'\''tmp'\''+chr(47),'\''scr'\''+'\''atch/'\'','\''venv'\''+'\''312'\''); hits=[i+1 for i,x in enumerate(markers) if x in s]; print('\''Evidence path redaction: '\''+('\''PASS (0 matches)'\'' if not hits else '\''FAIL '\''+repr(hits))); raise SystemExit(bool(hits))'
```

退出码：`0`。输出（仅本机路径脱敏）：

```text
Evidence path redaction: PASS (0 matches)
```

### R2 hashes（自包含命令重跑）

```bash
$VENV_PY -c "import hashlib,json; from pathlib import Path; m=json.loads(Path('docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json').read_text()); mismatches=[x['path'] for x in m['files'] if hashlib.sha256(Path(x['path']).read_bytes()).hexdigest()!=x['sha256']]; print(str(len(m['files']))+'/23 SHA-256 verified; mismatches='+repr(mismatches)); raise SystemExit(0 if len(m['files'])==23 and not mismatches else 1)"
```

退出码：`0`。完整输出：

```text
23/23 SHA-256 verified; mismatches=[]
```

## R3 profile 拒绝响应语义修正

本轮只修正根家庭契约及其镜像、架构、本证据与 manifest 五个文件。已读回 `mcp_server.py:153–160` 和 `mac_agent_api.py:374–396`：缺少 `read:l1` 时，REST `GET /agent/v1/profile` 返回 HTTP 403 `{"error":"forbidden"}`；Streamable HTTP `POST /agent/v1/mcp` 的 `tools/call get_member_profile` 返回 HTTP 200 JSON-RPC，`result.isError=true` 且工具内容为 `{"error":"forbidden"}`。业务层 403 保留用于服务端内部判定与脱敏审计，不是该 MCP 响应的传输状态。权限范围与端点实时验权不变。

以下 R3 只记录本轮实际重跑的确定性文档检查；未在 R3 新跑业务端点或设备现场，首次及 R2 测试记录保持原轮次。命令仍以 `$VENV_PY` 表示前述本地 Python 3.12 环境，路径脱敏与整包 PARTIAL 边界不变。

### R3 mirrors

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --mirrors-only
```

退出码：`0`。输出（环境路径已脱敏）：

```text
合同/fixture 镜像通过: 25 对
```

### R3 docs

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py
```

退出码：`0`。输出（环境路径已脱敏）：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
```

### R3 docs_changed

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/docs_check.py --changed
```

退出码：`0`。输出（环境路径已脱敏）：

```text
文档检查通过: 210 份 Markdown，1519 个本地链接，25 对镜像，38 个工作包
提示核对: ARCHITECTURE.md、services/health-server/README.md、docs/railway_technical_design.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、contracts/local_desktop_read_v2.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: apps/ios-healthbridge/README.md、docs/p6_release_gate_checklist.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md
提示核对: apps/macos-openhealth/README.md、contracts/local_desktop_read_v2.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/deployment/family_warehouse_and_agent_runbook.md、docs/STATUS.md
提示核对: packages/openhealth-agent-skill/README.md、packages/openhealth-agent-skill/SKILL.md、contracts/family_warehouse_and_agent_v1.md、contracts/insights_longevity_and_memory_v1.md、contracts/agent_daily_schedule_v1.md、docs/markdown_memory_spec_v1.md
提示核对: packages/relay-security/README.md、contracts/post_p6_ciphertext_relay.md、contracts/family_warehouse_and_agent_v1.md、docs/deployment/relay_mac_local.md
```

### R3 docs_tests

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY -m pytest scripts/test_docs_check.py -q
```

退出码：`0`。输出（环境路径已脱敏）：

```text
.................................                                        [100%]
33 passed in 0.18s
```

### R3 p0

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p0_acceptance.py
```

退出码：`0`。输出（环境路径已脱敏）：

```text
P0 acceptance smoke passed
```

### R3 p6

```bash
PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $VENV_PY scripts/p6_acceptance.py
```

退出码：`0`。输出（环境路径已脱敏）：

```text
P6 acceptance checks passed
```

### R3 diff_check

```bash
git diff --check
```

退出码：`0`。输出（环境路径已脱敏）：

```text
（无输出）
```

### R3 status

```bash
git status --short
```

退出码：`0`。输出（环境路径已脱敏）：

```text
 M AGENTS.md
 M ARCHITECTURE.md
 M ASSUMPTIONS.md
 M README.md
 M apps/ios-healthbridge/README.md
 M apps/macos-openhealth/README.md
 M contracts/agent_daily_schedule_v1.md
 M contracts/family_warehouse_and_agent_v1.md
 M contracts/insights_longevity_and_memory_v1.md
 M contracts/local_desktop_read_v2.md
 M docs/README.md
 M docs/STATUS.md
 M docs/catalog.yaml
 M docs/decision_links.md
 M docs/deployment/family_warehouse_and_agent_runbook.md
 M docs/scope_guardrails.md
 M mvp_task_package/contracts/agent_daily_schedule_v1.md
 M mvp_task_package/contracts/family_warehouse_and_agent_v1.md
 M mvp_task_package/contracts/insights_longevity_and_memory_v1.md
 M mvp_task_package/contracts/local_desktop_read_v2.md
 M packages/openhealth-agent-skill/README.md
 M packages/relay-security/README.md
 M services/health-server/README.md
?? docs/evidence/pr60_63_docs_consolidation_2026_12_09.md
?? docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json
```

### R3 integrity

```bash
$VENV_PY -c "from pathlib import Path; import hashlib,json; m=json.loads(Path('docs/evidence/pr60_63_docs_consolidation_manifest_2026_12_09.json').read_text()); bad=[x['path'] for x in m['files'] if hashlib.sha256(Path(x['path']).read_bytes()).hexdigest()!=x['sha256']]; s=Path('docs/evidence/pr60_63_docs_consolidation_2026_12_09.md').read_text(); markers=(chr(47)+'Users'+chr(47),chr(47)+'tmp'+chr(47),'scr'+'atch/','venv'+'312'); hits=[i+1 for i,x in enumerate(markers) if x in s]; print(str(len(m['files']))+'/23 SHA-256 verified; mismatches='+repr(bad)); print('Evidence path redaction: '+('PASS (0 matches)' if not hits else 'FAIL '+repr(hits))); raise SystemExit(bool(bad or hits or len(m['files'])!=23))"
```

退出码：`0`。输出（环境路径已脱敏）：

```text
23/23 SHA-256 verified; mismatches=[]
Evidence path redaction: PASS (0 matches)
```
