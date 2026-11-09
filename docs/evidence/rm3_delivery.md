---
evidence_id: rm3-main-delivery-2026-11-09
work_packages: [RM3]
checked_at: '2026-11-09T09:24:34+08:00'
code_baseline: bcbd2a0
worktree_state: dirty
change_manifest: docs/evidence/rm3_delivery_manifest.json
environment: macOS 27.2 arm64；Python 3.12；原生 SQLCipher 4.20.0；签名 Keychain / App Sandbox
data_class: 合成数据；一次性密钥；模型调用 0；Railway 操作 0
commands:
  - command: PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests scripts/relay_tests/test_rm1_runner.py
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - R18 的真实整机睡眠期间拉取与恢复按用户 2026-11-09 指令后置，仍未验收。
  - 主要功能通过可提交阶段 PR，不能因此宣称 RM3 完整包或发布门槛通过。
  - 当前签名 iPhone、真实 HealthKit 与 Railway 远端不在本轮结果中。
---

# RM3 主要功能交付

主要功能已通过验收，可按最新用户指令提交 PR、修复审查后合并并推进 RM4。完整 RM3 仍为 PARTIAL，因为用户明确把睡眠期间拉取与恢复放到主要功能开发和验收之后。验收标准没有删除，也没有用 SIGSTOP 或 GUI 锁屏代替真实睡眠。[调整后的工作顺序](../../mvp_task_package/post_p6/relay_mac/README.md#顺序与停点)

主要行为是 Mac 主动拉取密文，验证来源并解密，原子提交 SQLCipher 事实、幂等、任务与回执材料后签发 A2；独立沙箱 worker 只访问鉴权聚合任务 API。已修复事务/租约恢复、凭据冲突、错误网络响应、沙箱组权限和验收证据绑定的可执行审查问题。

- 72 项 Python 检查通过，其中 62 项 Mac 专项、10 项 RM1 验收入口回归；文档检查 128 份 Markdown、18 对镜像及检查器 33 项测试通过。
- Swift 基础库 8 项和普通 health-server/RW3 226 项已在本分支通过；之后只调整验收工具与文档，没有修改相应业务接线。
- [原生复跑](rm3_native_resume.md)与[机器结果](rm3_native_resume_results.json)证明真实 Keychain、实际签名隔离、两级确认、独立 worker、SQLCipher 与日志检查通过；首次入库 1.363 秒、进程恢复 59.436 秒。
- 睡眠观察器启动后未收到真实睡眠事件。收到用户后置指令后受控中断验收；退出码 130 是主动停止，不是业务失败。已回读 cleanup_pending=false、synthetic_keys_deleted=true，本轮测试仓库和恢复清单残留均为 0。

R18 补测工具已准备，相关时钟与等待回归通过；运行顺序移到 RM4 主要功能本地验收之后。届时重新创建合成资源，不保留当前测试密钥或后台进程等待用户。Railway、云模型和真实数据边界保持不变。
