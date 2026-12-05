---
evidence_id: family-live-acceptance-2026-12-04
work_packages: [PD-S2A, FM1, FM3, FM2, FM-FTUE-V1]
checked_at: '2026-12-04T22:12:56+08:00'
code_baseline: c729b6306b40749d220e1044de7e73a7b50deee1
worktree_state: dirty
change_manifest: docs/evidence/family_live_acceptance_2026_12_04_manifest.json
environment: macOS 27.2.1 arm64，Xcode 27.2，Swift 6.4，Python 3.12.13 隔离环境，原生 sqlcipher3，独立常驻家庭宿主机（已接入 Hermes Agent）与测试真机 iPhone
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
  - 家庭常驻生产宿主机按机主确认暂保持受控 file 密钥模式运行（不中断既有数据与中转）；签名 MacKeychainBridge 长连接系统钥匙串 Broker、断连自愈与缺失密钥 paused_key 故障关闭在另一台 Apple Silicon Mac 独立隔离仓库完成实机验证并清理归零（5 项测试钥匙串均回读 -25300）。
  - FM3 生产常驻宿主采用本机回环 127.0.0.1:18789 接入 Hermes Agent（未涉及跨主机 TLS 暴露）；写回幂等、跨成员隔离、L3 窄窗口、撤销与防抖 HMAC Webhook 重启续发探针在同宿主机独立隔离端口 18798 上执行并清理，避免向机主个人生产库写入测试记录。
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

## 二、`PD-S2A` 与 `FM1` 现场验收（Apple Silicon Mac 隔离实测）

- **Personal Team 签名与桌面构建**：刷新 Mac Personal Team provisioning profile（有效期至 `2026-12-11T12:41:24Z`），从 `main@c729b63` 重新编译并签名 `MacKeychainBridge.app`（`codesign --verify --deep --strict` 通过），构建 release 版 `OpenHealthMac.app`。
- **真实系统钥匙串长连接 Broker**：
  - `MacKeychainBridge --personal-keychain-broker` 以单常驻子进程运行，并在全部 12 个 `/local/v2/*` 读接口请求间保持同一 PID 复用；
  - 实测经真实系统钥匙串读出 `recipient` / `receipt` / `admin` 公钥，完成 `OHA-FAMILY-ACTIVATE-v1` Ed25519 签发与验签，非法签名域被拒绝；
  - `warehouse.db` 文件头经二进制校验确认为 SQLCipher 密文头（非明文 SQLite）。
- **桌面只读与多成员双凭据隔离**：
  - 全部 12 项 `/local/v2/*` 只读路由返回 `200`，响应头包含单值 `Cache-Control: no-store` 与 `X-Content-Type-Options: nosniff`，`/local/v2/status` 实时读出新 Mac profile（`severity=healthy, days_remaining=6`）；
  - `desktop-read` 凭据调用 `POST /local/v2/members` 被拒；`desktop-admin` 凭据完成第二成员创建、列举、`member_id` 隔离查询与 `400/404` 校验、成员专属 Agent Token 签发/越权 `member_id` 拒绝 `400`/撤销即刻 `401` 与成员删除；
  - release 版 `OpenHealthMac.app` 实机启动并稳定连接签名 Keychain 运行时，且 `launchd` 在 `mac_runtime` `SIGTERM` 退出后自动拉起新运行时与新签名 Broker。
- **故障关闭与清理**：
  - 强杀 `MacKeychainBridge` Broker 子进程后，运行时先 fail-closed 随后自动拉起新签名 Broker PID 并恢复 `200 database_ready=true`；
  - 删除隔离库 `warehouse` 钥匙串项后，实测 `/local/v2/status` 返回 `200 (database_ready=false, processor_status="paused_key")`，`/local/v2/overview` 与 `POST /local/v2/members` 返回 `503`，错误 Token 返回 `401`；
  - 其余 4 项测试钥匙串均精确删除并回读确认 `-25300`，零残留进程。

## 三、`FM3` 现场验收（常驻家庭宿主机 + Hermes Agent）

- **常驻宿主实机联调（`127.0.0.1:18789`）**：
  - 常驻家庭宿主机运行 `local.openhealthagent.family.owner` LaunchAgent 与 `/Applications/OpenHealthMac.app`（`main@c729b63`），外部常驻 Hermes Agent 已通过 `~/.hermes/config.yaml` 启用 `openhealth` `stdio` MCP 并加载 `openhealth-personal-agent/SKILL.md`；
  - 使用 Hermes 实际使用的成员只读/写回凭据文件，实测通过 `openhealth-cli`（`profile`、`freshness`、`list-records`）、`stdio` MCP（`2025-11-25`、9 个工具、`get_sync_freshness`）与 Streamable HTTP MCP（`GET 405`、`POST 200`、9 个工具）；
  - 实测 4 项实时安全边界拒绝：传 `member_id` 返回 `400`、未授 L3 读样本返回 `403`、伪造 `Host` 返回 `403`、用 Agent Token 访问桌面 `/local/v2/status` 返回 `401`；
  - `/local/v2/audit/events` 确认逐次生成脱敏 `agent-token` 审计记录（无健康原值、无 Token 明文）。
- **同宿主机隔离端口全链路探针（`127.0.0.1:18798`，测后清理）**：
  - 实测 `openhealth-cli write-record` 写回 `daily_brief` 幂等重放（`record_id` 与 `updated_at` 保持不变）且在 `/local/v2/records` 可见；
  - 实测跨成员记录不可见、L3 窄窗口边界（`<=24h & <=200` 返回 `200`、`>24h` 返回 `400`、`limit=201` 返回 `400`）与撤销 Token 即刻返回 `401`；
  - 实测防抖出站 Webhook（`debounce_sec=2`、启用 HMAC 签名）在入队后主动重启 `mac_runtime` 仍可靠续发至本机回环接收端，`X-OHA-Webhook-Signature` 验签通过，正文仅含 `oha-agent-webhook-v1` 约定的 7 个元数据字段。

## 四、`FM2` 与 `FM-FTUE-V1` 阶段进展与未完成项

- **本轮已核实**：
  - 常驻宿主对线上家庭 Relay 执行 `POST /local/v2/relay/verify` 返回 `200`（`reachable=true`、`authenticated=true`、`mailbox_supported=true`）；
  - 刷新 7 天 iOS Personal Team profile（有效期至 `2026-12-11T14:12:50Z`），从 `main@c729b63` 重新签名编译家庭版 `HealthBridge.app` 并安装至实体测试 iPhone；
  - `FM-FTUE-V1` 的签名 Keychain 与用户级 LaunchAgent 首次安装及幂等重跑已由第一、二节现场验证闭环。
- **尚未执行（因此 `FM2` 与 `FM-FTUE-V1` 保持 `IN_PROGRESS / PARTIAL`）**：
  - 实体 iPhone 摄像头扫描 Mac 在线配对信箱二维码、6 位短码核对与真机首次入库点亮开箱清单；
  - 实体 iPhone 撤销配对并沿用同 `device_id` 重配；
  - 实体 iPhone 快捷指令 `AppIntents`「同步健康数据」三态（解锁、暂停/拒权、锁屏受保护存储不可用）实测。

## 五、验收结论与禁止范围核对

- **结论**：`PD-S2A`、`FM1`、`FM3` 满足收口条件更新为 `DONE / PASS`；`FM2`、`FM-FTUE-V1` 维持 `IN_PROGRESS / PARTIAL`；`PD-S0`、`PD-S1` 及全部历史归档 `PARTIAL` 保持原状。
- **禁止范围核对**：零 HealthKit 写入、零人工假数据样本注入、零向公有云或日志输出明文密钥/健康原值、未触碰公开发布或旧全云归档路线。变更文件摘要见 [family_live_acceptance_2026_12_04_manifest.json](family_live_acceptance_2026_12_04_manifest.json)。
