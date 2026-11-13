---
evidence_id: rm5-queued-audit-local-2026-11-13
work_packages: [RM3, RM4, RM5]
checked_at: 2026-11-13
code_baseline: dd3874eb8c7bb4a3f3a4a402ddce0608a2ff962c
worktree_state: dirty
change_manifest: rm5_queued_audit_local_manifest.json
environment: macOS, Python 3.12.13 with locked native SQLCipher dependencies, Xcode simulator iPhone 17 Pro iOS 26.4
data_class: synthetic, disposable test keys, zero model calls
commands:
  - command: PYTHONPATH=scripts:services/health-server python -m pytest -q scripts/mac_processor_tests/test_evidence.py scripts/test_rm5_iphone_core.py scripts/test_rm_core_session.py
    result: PASS, 48 tests and 21 subtests
    exit_code: 0
  - command: XcodeBuildMCP test_sim, selected observation, synthetic-source, UI mapping and paired cleanup tests
    result: PASS, 6 tests, zero failures and skips
    exit_code: 0
  - command: XcodeBuildMCP build_sim, Release, CODE_SIGNING_ALLOWED=NO; inspect executable observation markers
    result: PASS, compiled without observation class or environment marker; compile-only, not physical signing evidence
    exit_code: 0
  - command: python scripts/rm5_remote_session.py --self-test --core-only --origin http://127.0.0.1:18436 --output /tmp/oha-rm5-queued-audit-core-20261113 --native-build /tmp/oha-rm4-native-v2-20261109 --phone-binary /tmp/oha-rm5-phone-build/out/Products/Debug/PhoneSyntheticProbe
    result: FAIL, KeyUnavailable -25308 before creating test keys; no batches sent; cleanup PASS
    exit_code: 1
  - command: make docs-check (isolated local Python environment)
    result: PASS, 155 Markdown files, 941 local links, 18 mirrors, 33 checker tests and P0/P6 gates
    exit_code: 0
  - command: git diff --check; independent read-only subagent review
    result: PASS, no remaining blocking findings
    exit_code: 0
result: PARTIAL
limitations:
  - Native full normal flow did not run after Keychain refused access; no key fallback was used.
  - Simulator tests prove observation mechanics and UI mapping, not physical iPhone HTTPS.
  - SQLCipher evidence tests use explicit in-memory test keys; they do not prove current native Keychain availability.
  - No Railway resources, deployment, physical iPhone run, new cloud window or model calls.
  - Historical remote screenshots, missing audit evidence and XCTest exit65 remain unchanged.
---

# 待上传与逐条审计入口的本地验证

**取证入口实现及自动检查通过，本轮原生完整复跑未完成。** 本次从 PR #36 合并后的 `main@dd3874e` 建立 `codex/rm5-queued-audit-evidence`，未修改另一 UI worktree。[机器结果](rm5_queued_audit_local_results.json)分列自动检查和真实 Keychain 失败，不把单元测试用的内存密钥当成原生验收。

## 实现与核心业务证据

| 改动 | 本地检查与实际边界 |
| --- | --- |
| App 真实队列刷新 | 正常采集并提交 checkpoint 后，在开始 HTTP 前刷新实际 Outbox。没有增加产品页面或伪造计数；现有“正在同步”标题下的非零“待上传”行用于取证 |
| 有界上传观察点 | 仅 Debug、独立合成 bundle 与规范 session UUID 可启用。自动触发不抢先上传；最多等待 300 秒。测试验证半写控制文件不会提前放行、匹配信号才放行、错误/到期不放行及精确清理；这是验收编排检查，不是业务恢复矩阵 |
| 真机入口与快照 | XCTest 新增 `queued_observed`、主动截图及 A1 保留相同批次数断言。host 只读实际 Outbox，校验签名/归属、批次文件名、checkpoint 和未收件状态；按批次分别复制到临时私有目录。放行前校验完整证据记录、散列与唯一性；先准备 runner 的 A1 等待，再发送 App 公开信号 |
| 同事务审计 | `relay.batch.commit` 在原入库事务写 `resource_id=commit_id`，scope/metadata 仍为空对象。没有 schema 迁移、历史回填或健康正文日志 |
| SQLCipher 只读关联 | 不调用会写登记的仓库构造器；`mode=ro`/`query_only`/读事务核对 batch→ingest/commit/job/receipt/audit。两批正常提交各有一条脱敏审计，读取连接拒绝 DELETE。旧关联缺失、重复或错误不会被记为 PASS |
| 跨端关联 | 快照用 batch/device/body/envelope 散列核对同一批次；模拟设备只读复制与真实 SQLCipher 的本地测试通过。该测试不是实体设备运行 |

`commit_audit_association` 通过只证明入库关联，回执签发/发布和 job 状态另列。事实、FULL writer、有效 A2、独立 worker 的原有校验保持；手机仍没有“查看处理结果”，不扩大功能范围。具体操作见[原生取证步骤](../deployment/relay_iphone_native.md#待上传与逐条审计取证)。

Python 48 项及 21 个子用例通过。模拟器 6 项包括 3 项观察点检查、合成来源不调用 HealthKit、界面状态映射，以及已配对清理回欢迎页；没有跳过。真机配置预检在任何设备操作前拒绝缺少观察点的 Release/旧构建，对应测试通过。Release 编译通过，产物无 `RM5_QUEUE_OBSERVATION` / `RM5QueueObservation` 标记，未运行 Release App，也不宣称当前真机签名已验收。

## 原生复跑与安全门禁

本地 `--self-test --core-only` 在 2026-11-13 10:22（Asia/Shanghai）调用原签名 Keychain helper 创建本轮密钥时返回 **-25308**，尚未开始合成批次收发；清理 PASS，无遗留错误。使用独立新 Python 环境及已核对源码/签名的原生产物；没有修改 Keychain 策略或改用文件 key。本轮安全日志窄时间查询未找到明确锁定消息，因此仅记为受保护密钥不可访问，不把以往“keychain is locked”归因自动套到此次。

该失败不覆盖[此前原生正常闭环 PASS](rm_core_native_pass.md)，也不能用过去的 PASS 给本轮新增审计快照背书。已请求用户确认 Mac 登录/解锁会话可用；待就绪后，用新输出目录完成原生复跑并追加证据。

HMAC、防重放、设备验签、SQLCipher、公私网边界和有效 A2 才释放机制未降低。本地审计专项使用真实 SQLCipher 和明确的内存测试密钥，不冒充当前 Keychain 证据。未向 Railway 执行任何动作。

## 后置项与运维清理

D01–D10 业务异常与恢复、Mac 睡眠及 iPhone 首次解锁前继续“用户要求后置”；不重跑历史通过项，未运行不加 PASS，不把它们列为本次核心前置。观察文件错误/超时和坏证据校验只检查新验收工具是否会误报，不是恢复专项验收。

本地测试保留脱敏结果、源码散列、编译日志和 xcresult；单元测试临时数据随 fixture 清除，原生失败运行清理完成。没有新增云资源、临时 GitHub/SSH 授权或费用。2026-11-12 远端窗口的最终平台回收/账单仍按[原记录](rm5_iphone_https_normal.md)独立核对，本轮没有刷新或改写。

## 剩余验收与远端窗口判断

1. **先完成本轮原生本地复跑**：当前 Mac 会话可访问 Data Protection Keychain，运行正常闭环并取得逐条审计快照；无需锁屏、睡眠或重启测试。
2. **审查并固定版本**：当前改动经 PR 审查合并后，固定手机/Mac/relay 的审核 SHA，重新构建；刷新实际 iPhone 连接、profile/entitlement 和空合成 scope，不复用旧“已就绪”结论。
3. **新远端窗口需用户确认**：旧项目、一次性密钥和本轮业务数据已清理，无法从旧环境补出缺失截图或有新关联的审计。补齐实体 iPhone 的“待上传 → A1 → A2”及逐条后台关联，必须恢复一个受限 HTTPS 验收窗口；本地入口检查本身不需要部署。
4. **部署前刷新平台与执行通道**：拟沿用 6 小时／$1、独立项目、relay＋临时私网 probe＋单卷及仅单仓库临时授权；配额/余额/删除及部署确认通道现场核实。先私网门禁后公开 HTTPS，避免重复上轮 G03 时序偏差。仅本轮资源清理，原 RW2 不动。
5. **窗口内只补正常证据**：真实非零待上传截图和只读 Outbox、A1 留存、Mac 同批 commit/审计、有效 A2 后释放、独立 worker 与真实 XCTest 退出 0/清理。已有功能 PASS 保留，不以新入口代替实际运行；正式构建隔离与整包后置条件仍单列。

RM3/RM4/RM5 整包及完整真机核心当前仍 PARTIAL；本地入口自动检查 PASS 的范围清晰，不以恢复项后置模糊已有正常功能交付。文档、链接、合同镜像及 33 项检查器测试、P0/P6 静态门槛通过；独立只读审查的可执行问题已修复，终审未发现阻断。本次停在本地，暂不部署 Railway。
