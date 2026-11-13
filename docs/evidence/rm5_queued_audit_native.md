---
evidence_id: rm5-queued-audit-native-2026-11-13
work_packages: [RM3, RM4, RM5]
checked_at: 2026-11-13
code_baseline: dd3874eb8c7bb4a3f3a4a402ddce0608a2ff962c
worktree_state: dirty
change_manifest: rm5_queued_audit_native_manifest.json
environment: macOS, Python 3.12.13 with native SQLCipher, signed Mac Keychain helper and independent worker, Swift synthetic client and loopback relay
data_class: synthetic, disposable native test keys, zero model calls
commands:
  - command: /tmp/oha-rm5-evidence-20261113/bin/python scripts/rm5_remote_session.py --self-test --core-only --origin http://127.0.0.1:18436 --output /tmp/oha-rm5-queued-audit-core-ready-20261113 --native-build /tmp/oha-rm4-native-v2-20261109 --phone-binary /tmp/oha-rm5-phone-build/out/Products/Debug/PhoneSyntheticProbe
    result: PASS, normal core flow, local safety gate and cleanup
    exit_code: 0
  - command: /tmp/oha-rm5-evidence-20261113/bin/python scripts/rm5_mac_evidence.py --owner-config /tmp/oha-rm5-queued-audit-core-ready-20261113/owner.json --output /tmp/oha-rm5-queued-audit-core-ready-20261113/commit-audit-cli.json
    result: PASS, one batch and one linked commit audit, zero unlinked audits; snapshot equals pipeline evidence
    exit_code: 0
  - command: independent readback of synthetic scope, temporary config files and loopback listener
    result: PASS, scope/configs absent and listener closed
    exit_code: 0
  - command: make docs-check; git diff --check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS covers local normal flow and the commit audit evidence CLI, not physical iPhone UI or Railway HTTPS.
  - The physical nonzero queued screenshot and new remote audit association remain pending a new approved window.
  - The previous -25308 failure remains recorded; availability in this login session does not establish its root cause or long-term availability.
  - Business exceptions, recovery, sleep and before-first-unlock remain deferred; RM3/RM4/RM5 stay PARTIAL.
---

# 原生正常闭环与逐条审计复跑通过

用户确认 Mac 已登录后，2026-11-13 11:13（Asia/Shanghai）从同一工作分支运行本地正常闭环，**退出 0 / PASS**。新增独立只读审计 CLI 也退出 0，使用真实原生 Keychain 和 SQLCipher，逐条关联结果与闭环内快照完全一致。[机器结果及原始文件散列](rm5_queued_audit_native_results.json)

这是[入口自动检查与首次失败](rm5_queued_audit_local.md)的独立续报。原 10:22 的 `-25308`、未收发批次和清理 PASS 保持原记录；没有修改 Keychain 策略、签名产物或换用文件密钥。此次可用只证明当前会话的实际操作成功，不推断此前锁定原因，也不证明锁屏/睡眠恢复。

## 核心业务功能

| 时点 | 本轮实际结果 |
| --- | --- |
| 上传前 | Swift 合成客户端已持久 batch/信封和 checkpoint；这是协议客户端，不是实体手机截图 |
| A1 后，Mac 未取件 | Outbox 保留 1 批，awaiting_mac=1、无 A2；Mac facts/batches/receipts/jobs_done 均为 0 |
| Mac 入库 | 1 条事实、1 批、1 个 commit、1 个 job；FULL 同步；在线入库观察耗时 1.27 秒，仅为此单批样本 |
| 逐条入库审计 | 原生 Keychain 取 key，SQLCipher 只读快照逐条核对 batch→ingest/commit/job/receipt/audit；1 条 `relay.batch.commit`，无未关联审计。独立 CLI 与闭环快照一致；输出仅计数、状态和不透明 ID 散列 |
| 有效 A2 后 | 回执已签发/发布，Swift 客户端验签并释放 Outbox，未确认批次从 1 变 0；此时 job 仍 queued、worker 完成审计为 0 |
| 独立 worker 后 | 签名 worker 进程退出 0，无 stdout/stderr；job=done 1、完成审计 1，持久结果与确定性复算一致 |

审计 CLI 自身的 `scope=commit_audit_association` 只证明关联，不能单独证明 A2 或分析。上表 A2/worker 结论来自同次闭环独立阶段检查；完整核心不会仅据 CLI PASS 判定。没有添加“查看处理结果”页面或其他功能。

## 安全门禁

同次本地 HMAC、即时 nonce 重放、错误/缺失签名、过期时间戳、角色及路由门禁通过；原生签名与源文件哈希核验通过，SQLCipher 文件未出现明文哨兵。五项一次性 Mac key 经原生 helper 创建、使用和删除；无文件/env key 回退。

边界检查针对 loopback relay，不等于 Railway 私网或 HTTPS 检查。手机端由 Swift 协议客户端代替，`phone_keychain_proven=false`、`physical_iphone_https=NOT_RUN` 保持明确；真实 iPhone 的上传前 UI 与文件状态仍需补验。零业务模型调用，无 Railway 创建、配置、部署或授权变更。

## 后置的异常与恢复

D01–D10、Mac 睡眠及 iPhone 首次解锁前继续“用户要求后置”，本轮均 NOT_RUN。不以此次登录后正常复跑冒称睡眠、锁屏或生命周期恢复通过；此前历史结果保留。

## 运维与清理

原生闭环清理 PASS，无 cleanup_errors；五项 key 删除后逐项读取均为 `errSecItemNotFound -25300`。独立回读确认本轮仓库及 Swift 客户端目录不存在，临时 owner/relay/probe 配置和清理日志已移除，loopback 18436 已关闭。只保留脱敏结果及审计快照，没有云资源或费用。本轮未触碰原 RW2，也未刷新上一轮平台回收/最终账单。

## 剩余验收与停点

本地原生阻断已解除；此前 48 项 Python/21 子用例、6 项模拟器及 Release 检查保留各自范围，本轮没有改代码或重复无关测试。文档检查及差异检查通过。

后续还需将当前改动经 PR 审查固定 SHA，并刷新实际 iPhone 的连接、签名/profile、合成 scope，以及 Mac Keychain 的即时可用性。用户确认新 **6 小时／$1** 受限窗口后，回读实际 Railway 配额/余额和写入/删除通道，才可部署独立环境补齐真机“待上传→A1→A2”、逐条后台审计关联及修复后 XCTest 全程退出 0。旧项目及测试密钥已清理，不能从旧窗口补出这些新证据。

当前仍**暂不创建资源或部署 Railway**。实体 iPhone 完整核心及 RM3/RM4/RM5 整包继续 PARTIAL；本次本地正常闭环和原生审计 CLI 可以明确报告 PASS。
