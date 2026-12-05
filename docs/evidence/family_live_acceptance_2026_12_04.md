---
evidence_id: family-live-acceptance-2026-12-04
work_packages: [PD-S2A, FM1, FM3, FM2, FM-FTUE-V1]
checked_at: '2026-12-04T22:12:56+08:00'
code_baseline: c6380eb6f234de86042e6f7f9e19dfd502a72a51
worktree_state: dirty
change_manifest: docs/evidence/family_live_acceptance_2026_12_04_manifest.json
environment: macOS 隔离验证环境与实体测试设备
data_class: 隔离临时密库与系统钥匙串测试项、常驻宿主脱敏状态/审计及边界探针（零健康原值写入、零假数据注入、零密钥泄露）
commands:
  - command: PYTHONPATH=services/health-server <pytest_python> -B -m pytest -q -p no:cacheprovider services/health-server/tests/test_ftue_mailbox_and_bootstrap.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server <pytest_python> -B -m pytest -q -p no:cacheprovider services/health-server/tests
    result: PASS
    exit_code: 0
  - command: codesign --verify --deep --strict <isolated_dir>/bin/MacKeychainBridge.app
    result: PASS
    exit_code: 0
  - command: make contract-mirrors && make docs-check
    result: PASS
    exit_code: 0
  - command: python3 scripts/docs_check.py --changed
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 本报告支持 PD-S2A、FM1、FM3 在所列现场范围内收口为 DONE/PASS；FM2 与 FM-FTUE-V1 仍维持 IN_PROGRESS/PARTIAL，实体 iPhone 相机单次扫码配对、首次真实入库、撤销重配与快捷指令 AppIntents 三态实测尚未执行。
  - OpenHealthMac.app 按组件设计使用 ad-hoc 签名（不持有钥匙串组权限），钥匙串隔离与签名边界由 Personal Team 签名的 MacKeychainBridge.app 承载。
  - 钥匙串隔离验证和常驻环境验证分别进行，不能相互替代。
  - FM3 读写边界验证采用隔离探针，未验证跨主机 TLS。
  - PD-S0（旧 RW2 最终账单核对）按机主指令本轮暂缓，PD-S1 真实自然零值维持 NOT_OBSERVED，历史归档 PARTIAL 均未改写。
---

# 2026-12-04 家庭路线现场验收与 `mac_bootstrap` 真实 `launchd` 修复记录

本记录归档 2026-12-04 在真实 macOS 环境中完成的 `PD-S2A`、`FM1`、`FM3` 现场验收，`FM2` / `FM-FTUE-V1` 阶段进展，以及现场暴露的两处 `mac_bootstrap.py` 真实 `launchctl` 缺陷修复与独立审查结果。

## 一、现场暴露的 `mac_bootstrap.py` 真实 `launchctl` 缺陷与修复

在真实 macOS 27.2.1 上以签名 `MacKeychainBridge.app` 执行 `python3 -m health_server.mac_admin bootstrap --install-launchd` 时，暴露出两处此前仅在 mock `launchctl` 单测中未触发的真实系统行为问题：

1. **首次安装触发 `launchd` 10 秒 `ThrottleInterval` 导致 8 秒超时**：plist 配置 `RunAtLoad=True`，`launchctl bootstrap` 注册即拉起 `mac_runtime`；紧接着调用 `launchctl kickstart -kp` 会 `SIGTERM` 刚启动的进程，触发 `launchd` 默认 10 秒节流并超出 `_launchctl` 的 8 秒超时（`subprocess.TimeoutExpired`）。
2. **`bootout` 紧接 `bootstrap` 异步卸载竞态**：已有服务运行时，`launchctl bootout` 返回 0 但 `launchd` 仍在异步清理服务定义，紧接执行 `launchctl bootstrap` 报 `Bootstrap failed: 5: Input/output error`（退出码 5），导致幂等重跑与升级失败。

### 变更文件与实现摘要

- `services/health-server/health_server/mac_bootstrap.py`：
  - `_launchctl` 新增可选 `timeout=8` 参数；
  - `_unload` 在 `bootout` 后按 8 秒有界截止（与 `_wait_for_owner_lock` 对齐）、50 毫秒截断轮询 `launchctl print`，每次调用前检查剩余预算并将 `remaining` 传给子进程，仅在 `returncode == 113`（服务不存在）时确认卸载完成，其他查询错误立即抛 `MacConfigError` 并在回滚路径保留 plist；
  - `_install` 注册循环仅对退出码 5（EIO）在 3 秒有界截止内以 `0.1 / 0.2 / 0.4`（上限 `0.5` 秒）退避重试，同样在发命令前检查并传递 `remaining`，非 5 错误立即失败；
  - `bootstrap` 注册完成后改用 `launchctl kickstart -p`（不带 `-k`），保留 `RunAtLoad=True` 已拉起的进程而不触发节流。
- `services/health-server/tests/test_ftue_mailbox_and_bootstrap.py`：
  - 测试假 runner 对齐真实 macOS 状态码（`bootout=3`、`print=113`），并在 `bootstrap`（`RunAtLoad`）阶段启动子进程验证 `kickstart -p` 复用同进程；
  - 补齐慢退出（3 秒 / 7.5 秒）、延迟标签复用（0.7 秒 / 1.5 秒）、持久 EIO、非 5 错误、查询失败保留 plist 以及命令耗时推进触达有界截止的全部边界回归测试。

### 自动化、审查与真实 `launchd` 复测结果

- 专项测试：`test_ftue_mailbox_and_bootstrap.py` **75 passed**（1 条 Starlette httpx 弃用警告）；
- 后端全量：`services/health-server/tests` **475 passed**（1 条 Starlette httpx 弃用警告）；
- 独立只读终审（三轮审查迭代收敛）：结论 **`通过`（0 Blocker / 0 Major / 0 Minor）**；
- 真实 macOS `launchd` 复测（配真实签名 `MacKeychainBridge.app`）：
  - 首次 `mac_admin bootstrap --install-launchd` 一次返回 `service_started: true`；
  - 运行中幂等重跑 `mac_admin bootstrap --install-launchd` 平滑卸载旧进程并拉起新 PID，再次返回 `service_started: true`；
  - 测后卸载移除临时 LaunchAgent，5 项测试钥匙串全部删除并逐项回读确认 `-25300`（缺失）。

## 二、PD-S2A 与 FM1

现场验证了桌面启动、加密存储及钥匙串访问。故障关闭和密钥清理在隔离环境完成。

## 三、FM3

授权工具发现、只读访问和审计通过。隔离探针覆盖写回幂等、跨成员隔离、撤销与重启重试，未覆盖跨主机传输。

## 四、FM2 与 FM-FTUE-V1

中转鉴权与信箱探测已完成。实体相机扫码、首次入库、撤销重配与快捷指令验证仍待完成。公开版本省略实际主机配置、访问路径、设备和签名信息。

## 五、验收结论与禁止范围核对

- **结论**：`PD-S2A`、`FM1`、`FM3` 满足收口条件更新为 `DONE / PASS`；`FM2`、`FM-FTUE-V1` 维持 `IN_PROGRESS / PARTIAL`；`PD-S0`、`PD-S1` 及全部历史归档 `PARTIAL` 保持原状。
- **禁止范围核对**：零 HealthKit 写入、零人工假数据样本注入、零向公有云或日志输出明文密钥/健康原值、未触碰公开发布或旧全云归档路线。变更文件摘要见 [family_live_acceptance_2026_12_04_manifest.json](family_live_acceptance_2026_12_04_manifest.json)。
