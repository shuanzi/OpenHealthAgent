---
evidence_id: rw4-local-encrypted-synthetic-2026-11-07
work_packages: [RW4]
checked_at: '2026-11-07T11:43:54+08:00'
code_baseline: 94cc0b484f5817334063cfae0980191f8262ab6c
worktree_state: dirty
change_manifest: docs/evidence/rw4_manifest.json
environment: macOS、OrbStack、Linux amd64 Docker；iOS 26.4 iPhone 17 Pro Simulator，本地 ad-hoc 签名
data_class: 版本化合成 fixture、临时仓库、随机测试凭据、确定性 worker；模型调用 0
commands:
  - {command: 'make rw4-storage-tests', result: PASS, exit_code: 0}
  - {command: "Docker pytest test_rw4_storage.py -k 'not real_30_second'", result: PASS, exit_code: 0}
  - {command: 'make rw4-local-check', result: PASS, exit_code: 0}
  - {command: 'make railway-core-check', result: PASS, exit_code: 0}
  - {command: 'pytest scripts/test_p5_acceptance.py and python scripts/p5_acceptance.py', result: PASS, exit_code: 0}
  - {command: 'python -m pytest -q scripts/test_p6_diagnostics.py (isolated uv environment)', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health test', result: PASS, exit_code: 0}
  - {command: 'xcodebuild test HealthBridgeTests / iOS 26.4 iPhone 17 Pro Simulator / ad-hoc signing', result: PASS, exit_code: 0}
  - {command: 'make docs-check (isolated uv environment)', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 本地 key 环境注入模拟 sealed 方案；未配置或部署 Railway，也未验证平台变量、费用、远端重部署和平台删除保留。
  - 当前签名 iPhone、Data Protection、云托管同意与真实数据上传未验收；本地通过不使 RW4 整包或 Private Beta READY。
  - 无在线 rekey、备份或恢复；key 丢失后历史数据无法恢复。
---

# RW4 本地加密合成验收

本报告仅覆盖用户于 2026-11-07 授权的本地合成实现，依据[云仓库合同](../../contracts/post_p6_cloud_storage_security.md)和 [RW4 工作包](../../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md)。**本地实现与合成验收通过。** Railway 平台及当前签名 iPhone 未执行验证，RW4 整包仍为 PARTIAL。

## 实现范围

- 增加 `railway-secure-synthetic` / test profile、固定 SQLCipher wheel 的 runtime 镜像、显式初始化和仓库身份验证。公共/私网、业务/诊断/readiness 统一使用受控加密连接；标准本地明文测试路径保留。
- 持久设备状态、已登记凭据指纹、签名重放记录和服务凭据撤销摘要。变更配置不会自动登记新设备 key，撤销也不会在重启时复活；ingest 在真实写事务中再次检查设备资格。
- 安全 profile 在最终写文件入口禁止 Inbox JSON/Markdown 和报告派生文件。receiver 的独立安全模式只保存通知去重/处理元数据；含旧健康正文的收件库拒绝启用此模式。
- 增加受控命令及运行锁，仓库删除核对 UUID、固定路径和资源 allowlist，中断保持拒绝启动并可重试。iOS 增加断开同步与删除本机数据的确认交互、持久暂停、失败重试；不写入或删除 HealthKit。

## 实际加密构建

| 项目 | 本轮观测 |
| --- | --- |
| 目标 | Python 3.12.15、Linux amd64 |
| driver | sqlcipher3 0.6.5；安装使用 `--only-binary=:all:` 和 `--require-hashes` |
| wheel SHA-256 | `fc60aa16b9fe676797cdfcb9988f0b7cc0fda1fe1b2d7fc31a8648c7c786ebf1` |
| cipher / SQLite | SQLCipher 4.20.0 community / SQLite 3.54.1 |
| crypto provider | openssl / OpenSSL 3.6.0 1 Oct 2025 |
| temp_store | 2（内存） |

镜像构建输入为[专用 Dockerfile](../../deployment/railway/rw4-secure/Dockerfile)、[driver 锁文件](../../deployment/railway/rw4-secure/requirements.lock)及既有运行依赖锁。上游来源为 [sqlcipher3](https://github.com/coleifer/sqlcipher3)、[SQLCipher](https://github.com/sqlcipher/sqlcipher)；本轮直接运行 wheel 验证，并未声称从上游源码独立复现二进制。

## 执行结果

- Python 全量 server/RW3 回归 **234 项通过**，包括真实 30 秒任务占额测试。随后补齐 dispatch 撤销和明文 profile 显式配置检查，最终定向复测 **16 项通过**（本次未重跑已通过的 30 秒用例）。
- 原 RW1 容器验收通过（启动失败、15 秒请求头期限、路由、报告恢复、出站与重启）；P6 本地启动/诊断 **13 项通过**；Node 确定性 worker/客户端 **84 项通过**。
- iOS 模拟器使用 ad-hoc 签名，**155 项单元测试通过**；P5 安全扫描器 **62 项回归**及静态验收通过。包含新的清理用例与既有真实 Keychain API 用例；不是当前签名 iPhone 或人工 UI smoke 证据。
- `make rw4-local-check` 完整通过，末尾执行仓库删除两次，并清理本轮全部专属业务容器/网络/卷。
- 文档检查 **104 份 Markdown、526 个本地链接、15 对镜像**通过，检查器 **33 项测试**及 P0/P6 静态门槛通过。

复现使用 [runbook](../deployment/rw4_local_security.md)和 Makefile 入口。定向命令为 `python -m pytest -q -p no:cacheprovider services/health-server/tests/test_rw4_storage.py -k 'not real_30_second'`，在与 `rw4-storage-tests` 相同的隔离容器内执行。

## 验证矩阵

| 场景 | 观测与判定 |
| --- | --- |
| 实际加密 | 正确 key 可建库、迁移与重开；普通 SQLite 和错 key 读取失败；缺 key/driver、错误身份、缺 DB、旧明文库拒绝。失败不覆盖原文件 |
| 文件与崩溃 | 子进程提交 WAL 后直接退出，WAL 仍存在且未发现合成正文标记，正确 key 可恢复；检查内存 temp_store；SHM/身份元数据未被冒称为加密 |
| 持久防重放与撤销 | 8 个并发相同签名登记仅 1 个获准；重启仍拒绝重放；撤销持久生效；写入事务拒绝验签后被撤销的设备；重新登记拒绝被撤销 key |
| 服务与边界 | 8080 公网模拟与同环境直连均拒绝无签名上传；公共摘要 404；私网 JSON/Markdown 可读，reader/worker 撤销后 401；缺库 readiness 503 且不新建 DB |
| 超时与并发 | 使用真实 30 秒响应预算和 SQLCipher ingest；4 个任务返回 503 后仍占用 4 个名额，第 5 个请求 429，healthz 200；放行后台任务后名额归零，新上传 202，最终 5 批事实 |
| 四容器链路 | 独立 server、确定性 OpenClaw worker、发送器、普通接收器；签名上传生成 1 份报告、1 条 ack、1 条投递和 1 条收件；receiver 完成摘要读取且 Markdown 留存 0；server Inbox 为空 |
| 本地删除 | 运行锁、错误 UUID、符号链接越界均拒绝；注入删除故障后启动拒绝；同 ID 重试成功且外部文件未触及；key 丢失仍可删除；完整链路停止后执行删除两次通过 |
| iOS | 断开保留待上传队列并移除配对/secret；Keychain 删除失败后重新构造清理器仍保留待办及暂停状态，重试清空应用数据；模拟器 Keychain 与已有单元测试回归 |
| 零模型与清理 | 合成 fixture＋现有确定性 worker，无模型凭据；业务容器沿用内部网络和 server 出站 tripwire；结束时清除验收专属容器、网络、仓库与收件卷 |

## 本轮发现与修复

实际测试发现 ingest 后重建摘要另有直接写 Inbox 的路径，已把保护移至最终文件写入入口，并由内容不落盘用例与四容器检查验证。设备凭据也增加持久登记指纹，避免修改环境配置绕过显式重新登记。

验收驱动原先按两个事件期待两条 ack，但既有协议由一次日更新 ack 同时消费相关事件；已改为验证 1 条 ack。另将私网探测从 localhost 改为绑定的内部网络地址。两项均保留既有业务协议。

iOS 首次禁用代码签名运行时，既有 Keychain 用例返回 entitlement 错误 `-34018`；改用模拟器 ad-hoc 签名后重新运行。P6 launcher 的 Node 依赖在宿主现有 Node 环境验证；未将测试环境缺依赖视为业务通过。

## 完成边界

变更文件及 SHA-256 见[本轮 manifest](rw4_manifest.json)，可重复命令和删除限制见 [runbook](../deployment/rw4_local_security.md)。本地验收已完成，暂不部署 Railway；远端 sealed 注入/重部署、平台 key/日志/卷/备份保留、当前签名 iPhone、真实数据授权仍是后续条件。RW4 整包保持 PARTIAL，D3、RW5、RW6 未推进。
