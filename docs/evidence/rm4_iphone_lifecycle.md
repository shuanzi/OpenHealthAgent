---
evidence_id: rm4-iphone-production-lifecycle-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T22:55:18.172843+08:00'
code_baseline: 1db009a9c4b16ca5db2a97b9f5cf49956fc95da9
worktree_state: dirty
change_manifest: docs/evidence/rm4_iphone_lifecycle_manifest.json
environment: iPhone XS Max 实体设备；iOS 18.7.7；USB；Xcode 27.2；独立 Apple Development 合成 App
data_class: 合成数据；一次性测试密钥；业务模型调用 0；Railway 操作 0
commands:
  - command: xcodebuild build-for-testing（独立合成签名构建）
    result: PASS
    exit_code: 0
  - command: xcodebuild test-without-building（lifecycle prepare；真实 Keychain 与生产队列目录）
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase observe（当前实体设备；本机参数）
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase verify（重开 App 后原生核对）
    result: PASS
    exit_code: 0
  - command: python3 scripts/p5_acceptance.py
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - iPhone 重启首次解锁前及首次解锁恢复仍在等待用户操作；暂保留本轮合成队列供补测。
  - A1 由测试 peer 准备；实际生产 App 使用不可达的固定 HTTPS 测试 origin，不代表远端 relay 或 Mac 入库成功。
  - 本轮只验证网络失败下的真实队列调度/保留，不替代 HTTPS 成功传输、iOS 持续后台运行或产品发布验收。
  - R18 Mac 睡眠继续暂缓，无 Railway 配置或部署。
---

# 实体 iPhone 真实队列的前后台与重开验收

真实生产 App 在前台按周期重试、退后台后停止周期重试，回前台加重开这一组合操作之后恢复。首轮快照不能单独证明回前台恢复；该问题已在[审查修复验收](rm4_iphone_lifecycle_review_fix.md)中分别采样并补证。未取得 A2 的原始批次、信封字节与真实 Keychain 签名身份在重开 App 后均保留。首轮机器结果见[JSON](rm4_iphone_lifecycle_results.json)，保持当时观察器输出，不把原有组合判据当作独立证据。本轮不使用 UI fixture 冒充运行调度；[前一轮真机报告](rm4_iphone.md)的证据保持原范围。

## 场景与隔离

使用 PR #23 之后的 `main@1db009a` 与独立 `local.openhealthagent.rm4synthetic.HealthBridge` 容器。准备/核对阶段的 XCTest 宿主使用原有 fixture 参数，避免它与队列操作并发；运行观察阶段不带 `--ui-test-state`，实际加载生产 AppModel、PhoneKeychain、PhoneOutbox、URLSession 和前台调度。

原生准备工具通过测试 peer 写入一个已获 A1、未获 A2 的合成批次，再启动实际 App。App 自身还通过 `SyntheticRelayHealthStore` 生成两份合成批次；没有调用真实 HealthKit。固定 HTTPS origin 为 `synthetic.invalid`，设计上无法连接，验证网络失败时的持久保留与重试，不放宽生产 TLS 策略。A1 是准备夹具，不是实际云服务收件证据。

测试凭据只写真实 iPhone Keychain；公开恢复 journal 在 key 创建前持久化。Mac 只回读文件名、更新时间等元数据和脱敏检查结果，不导出原始批次或 key。正文、信封和 checkpoint 保持在 iPhone 受保护容器内。

## 已观察结果

生产 App 前台停留 68 秒，超过 60 秒轮询周期；后台停留 68 秒；之后回前台并终止/重新启动 App。XCUITest 检查实际进程前后台状态与业务入口，宿主观察器分别在前台第 5 秒、后台第 5/63 秒及重开后读回全部队列文件元数据。

| 检查 | 结果 |
| --- | --- |
| 前台周期重试 | PASS：队列最新写入由 14:47:24 UTC 前进到 14:48:27 UTC |
| 后台暂停 | PASS：后台第 5/63 秒所有三个批次的更新时间完全相同；不是只观察最初批次 |
| 回前台与重开组合 | PASS：恢复后队列更新到 14:49:56 UTC，原批次仍存在；不能独立归因到回前台，补证见审查修复记录 |
| 内容与身份 | PASS：重开后原批次和信封 SHA-256 与准备时一致；没有 verifiedReceipt；签名 key 导出的公钥与 owner 一致 |
| 真实 App 运行 | PASS：观察阶段未传 fixture 启动参数；实际生产入口与前台调度运行，业务主界面可用 |
| 日志 | 合成正文哨兵未出现在本轮测试日志；只有状态标记/计数/时间等验收元数据 |

第一次观察器只盯住最初的一个批次，因此漏看调度器对另一个更早到期条目的正常重试，并返回 FAIL；这不是业务缺陷。检查完整文件快照后，将判据改为整个队列，版本化工具重新执行全部观察流程返回 PASS。未修改生产调度或放宽“后台不能继续周期重试”的要求。

## 重启、清理和剩余边界

首次解锁前的系统状态、访问门禁及解锁后的恢复尚待本轮设备操作。当前只保留独立合成 App 中的队列和恢复 journal，补测后使用 `cleanup` 阶段删除全部本轮 key、队列和 checkpoint 并回读核实；不清理用户原应用、系统健康数据或其他 Keychain scope。

这项观察覆盖已运行并被切换到后台的 App，不承诺 iOS 会持续授予后台 CPU。成功 HTTPS 上传和远端部署仍按 RM5 单独验收；Mac 睡眠按用户要求暂缓。
