---
evidence_id: phone-results-local-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: 78e52ebfb6b42b917140ca8df79dc68b4177a47e
worktree_state: dirty
environment: macOS，CPython 3.12，Swift 原生协议客户端，本机临时 relay
data_class: synthetic
commands:
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server python -m pytest -q
      scripts/relay_queue_tests/test_results.py scripts/relay_queue_tests/test_api.py
      scripts/relay_queue_tests/test_queue.py -k 'result or allowlist or control_body or a1_claim_a2 or unknown_or_partial'
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server python -m pytest -q -c /dev/null --noconftest
      scripts/mac_processor_tests/test_results.py scripts/mac_processor_tests/test_config.py
      scripts/mac_processor_tests/test_store.py::test_atomic_facts_job_receipt_and_new_envelope_dedup
      scripts/mac_processor_tests/test_jobs.py::test_worker_audits_only_successful_claims
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 技术验证仅限合成数据，模型调用为零。
  - 本地 HTTPS 验证采用一次性证书及同一个 RelayApp，不提供 Railway 平台证据。
  - 结果回程的实体 iPhone HTTPS 尚未执行。
  - 业务异常与恢复及首次解锁前继续后置。
---

# 手机处理结果本地证据

工作基线为 `main@78e52eb` 加本轮候选变更。范围以[决定 0006](../decisions/0006-relay-phone-results.md)和[工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)为准。既有 RM5 C01–C06 结果保存在[独立窗口证据](rm5_final_remote_window.md)。

## 核心功能

Python 新结果路径的聚焦回归为 14 项通过，含 10 项结果协议和接口测试。用签名 A2 建立结果归属，核对原始 JCS 密文字节、受信 Mac 公钥验签和端侧解密。Mac 聚焦回归 24 项通过，验证实际 Darwin SQLCipher 4.20.0 上的完成时间、任务审计、固定投递密文和旧配置路径。签名 helper、worker 和协议客户端构建通过。完整原生链路预检在创建结果签名 Keychain 条目时返回 `-25308`，该时段系统日志报告钥匙串锁定。普通进程与 Aqua Launch Services 入口均返回相同状态，两项测试条目清理后读回 `-25300`。本轮尚未取得实际原生结果闭环。iPhone 17 Pro 模拟器（iOS 26.4）通过 6 项应用单测和 2 项界面用例。界面合成 fixture 核对已入库等待、结果可读、步数、睡眠时长和缺项与零值。旧 v1 两级确认和引导仍通过。验收器 Python 专项 30 项通过。最终 SwiftPM 通过 30 项，含 11 项 RelaySecurity 和 19 项 RelayPhone，三个结果向量测试包含在 RelaySecurity 内。实体 iPhone 真实 HTTPS 结果查看未执行。

## 安全门禁

本机直连 8080 和本地 HTTPS 复用同一个 RelayProtocol、RelayApp 和 SQLite 队列。两侧均通过匿名探针、合法发布及读取、401/405、三组跨归属 404 与同 nonce 409 检查。HTTPS 的一次性证书只配置到测试客户端。测试结束后删除证书、密钥和临时队列。结果接口拒绝无 A2、越权、坏签名、旧 profile 和已过期的结果。原 A2 字段和旧 profile 不变，旧验收 probe 的正常路由分发重验为 401/405/404，healthz 200。

## 后置异常与恢复

D01–D10、首次解锁前和 Mac 睡眠继续后置。固定签名期限、跨归属及即时 nonce 的聚焦检查属于必要安全门禁。旧 30 秒名额探针本次只验证正常分发。

## 运维与清理

本轮仅本机及测试设备可执行入口，无 Railway 新资源、发布或授权。各声明按独立协议客户端、模拟器、原生运行及实际设备四层保留。原始签名资料、完整日志及个人设备信息保存在限权本机目录。
