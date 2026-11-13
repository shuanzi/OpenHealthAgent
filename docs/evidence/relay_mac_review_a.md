---
evidence_id: relay-mac-review-a-2026-11-13
work_packages: [RM-REVIEW-A, RM2, RM3]
checked_at: '2026-11-13T17:25:00+08:00'
code_baseline: b92a22b776c4988d2101927b3762f80dac192417
worktree_state: clean
environment: macOS 27.2 arm64，CPython 3.12.13，Darwin SQLCipher 0.6.5，独立 Python 环境
data_class: 合成数据、内存一次性密钥、零模型调用、零 Railway 操作
commands:
  - command: PYTHONPATH=services/health-server python -m pytest -q scripts/test_rm2_tools.py scripts/mac_processor_tests/test_jobs.py::test_worker_audits_only_successful_claims services/health-server/tests/test_ingest_normalization.py services/health-server/tests/test_ingest.py::test_ingest_invalid_datetime_response_and_logs_omit_raw_input --tb=short
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - RM2 测试使用模拟外部命令和 JUnit 输出。本轮未执行完整 Docker gate、容器重启或恢复验收。
  - worker 测试使用临时 SQLCipher 和内存密钥。未调用原生 Keychain、实体 iPhone 或远端服务。
  - RM3、RM4、RM5 整包状态仍为 PARTIAL。包 B、包 C 和待授权远端证据另行记录。
---

# 修复包 A 聚焦验收

[审查处置计划](../relay_mac_review_plan.md)中的包 A 已完成本地聚焦验证，共 28 项通过。开发依赖的 Starlette TestClient 产生一条弃用警告，未影响测试执行。

文档检查覆盖 159 份 Markdown、963 个本地链接、18 对镜像和 24 个工作包。检查器的 33 项测试与既有 P0、P6 文档门禁均通过。

| 项目 | 结果 |
| --- | --- |
| 领取审计 | 临时 SQLCipher 中空队列、成功领取、活跃租约期间空轮询后的领取审计计数依次为 0、1、1。旧实现首次空轮询计数为 1。 |
| RM2 入口与共享探针 | `-O`、`PYTHONOPTIMIZE=1` 在执行验证前返回非零。非法阶段在读取凭据或发请求前被拒绝。模拟双栈／出站、队列完整性或运行镜像检查缺失时，均无 PASS 报告。 |
| JUnit 门禁 | 记录实际执行数。模拟 pytest 非零退出、报告缺失或损坏、必需模块缺失、计数不一致、失败／错误／跳过均不能通过。 |
| 脱敏 | 日期和持久时区解析的格式化异常链不含合成哨兵。合法签名下的非法日期仍返回固定 400，日志不含哨兵，批次未入库。 |

当前结果只覆盖新增审计行为、脚本门禁和异常脱敏。[既有 RM2 实际容器验收](rm2_queue.md)保留其原执行范围。异常与恢复验收继续后置，本包不新增 Railway 资源。
