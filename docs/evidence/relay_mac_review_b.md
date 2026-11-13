---
evidence_id: relay-mac-review-b-2026-11-13
work_packages: [RM-REVIEW-B, RM3]
checked_at: '2026-11-13T17:43:49+08:00'
code_baseline: 808ffdcb39d9633b69dc516669b0edd69dbf0cca
worktree_state: clean
environment: macOS 27.2 arm64，CPython 3.12.13，SQLCipher 4.20.0 community，sqlcipher3 0.6.5
data_class: 合成数据、内存一次性密钥、零模型调用、零 Railway 操作
commands:
  - command: >-
      PYTHONPATH=services/health-server python -m pytest -q -c /dev/null --noconftest
      scripts/mac_processor_tests/test_puller.py::test_precommit_release_uses_fresh_credential_and_fixed_reason
      scripts/mac_processor_tests/test_puller.py::test_release_auth_failure_waits_for_lease_expiry
      scripts/mac_processor_tests/test_puller.py::test_release_requires_certain_precommit_rollback
      scripts/mac_processor_tests/test_puller.py::test_postcommit_error_does_not_release_accepted_batch
      scripts/mac_processor_tests/test_puller.py::test_permanent_rejection_reports_only_confirmed_quarantine
      scripts/mac_processor_tests/test_store.py::test_final_key_check_rolls_back_batch_and_commit_audit
      scripts/mac_processor_tests/test_store.py::test_lease_expiring_during_final_key_read_rolls_back
      --tb=short
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 传输通过本地交换替身接入合成 RelayQueue，鉴权使用实际签名与撤销检查。Mac 入库使用临时 SQLCipher 和内存密钥。
  - 未调用原生 Keychain，未连接设备、Railway 或其他远端服务。局部失败注入不计为 D01–D10 系统恢复验收。
  - RM3、RM4、RM5 完整条件继续 PARTIAL，包 C 和待授权远端证据另行处理。
---

# 修复包 B 聚焦验收

[审查处置计划](../relay_mac_review_plan.md)中的包 B 已完成本地定向验证。首轮改动后执行了 puller、store、evidence 三个测试文件的 42 项本地函数和组件回归，全部通过。收窄错误范围和断言后，在固定源码候选上执行上述 7 个测试节点的 20 个用例，全部通过。两次记录对应不同候选，不累计为同一轮通过数。

文档检查覆盖 160 份 Markdown、964 个本地链接、18 对镜像和 24 个工作包。检查器的 33 项测试及既有 P0、P6 文档门禁均通过。

| 项目 | 观察结果 |
| --- | --- |
| 提前释放 | 已确认无既有回执且回滚和关闭成功时，recipient key 拒绝或可恢复存储错误只发一次固定原因的 release。消费密钥在请求签名前重新读取。权限错误不按可恢复存储错误释放。 |
| 无法重新鉴权 | 全部密钥不可用、consumer 已撤销或仓库访问失败时，release 无法发送。旧租约自然到期，旧 claim 不进入下一轮入库。 |
| 事务结果边界 | 存在既有回执、COMMIT 已发起且结果不明、回滚／关闭报错或本地租约检查已过期时均不主动释放。入库后的 key 拒绝和状态冲突保留持久回执材料。 |
| 远端状态确认 | 隔离响应须与原协议、信封 ID、摘要及期限匹配，且没有成功回执。摘要错误、携带回执及响应丢失均不报告已隔离。 |
| 提交前密钥复查 | 入库审计 SQL 已执行后，注入最终仓库 key 拒绝或值变化。原始事实、旧入口批次表、RM3 批次、任务、回执材料和本次关联审计全部回滚，连接关闭。原有读 key 期间租约到期用例继续通过。 |

变更集中于 Mac 拉取和 SQLCipher 事务边界、对应聚焦测试，以及合同与运行说明。现有 120 秒租约、8 次失败隔离、TTL、A2 验签和手机清理条件继续适用。断电耐久性、原生密钥可用性及进程／设备恢复另按原验收计划取证。
