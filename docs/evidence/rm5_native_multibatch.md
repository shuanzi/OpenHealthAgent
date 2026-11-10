---
evidence_id: rm5-native-multibatch-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T17:52:20+08:00'
code_baseline: 68a9b8e3dadefebb6ae65dec4048992193711b30
worktree_state: clean
environment: macOS arm64；Python 3.12.13；原生签名 Keychain helper/worker；Swift 客户端；loopback relay
data_class: 合成数据；一次性 Keychain scope；业务模型调用 0
commands:
  - command: python3 scripts/rm5_remote_session.py --self-test（输出 /tmp/oha-rm5-session-drain-ready-20261110；实际签名与客户端路径留本机）
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 仅覆盖本地原生执行包，不代表 Railway 远端矩阵通过。
  - 独立 Swift 协议客户端不代表实体 iPhone 文件与 Keychain 行为。
  - 不包含 Mac 睡眠或 iPhone 首次解锁前验收。
---

# RM5 连续双批次与重开恢复

用户确认本机会话可用后，最新原生 self-test 返回 0，结果与清理均为 PASS。[机器结果](rm5_native_multibatch_results.json)保留完整脱敏计数；[此前访问失败](rm5_worker_drain.md)保持原结论。

本次先连续排入两批、保持 Mac 停止，观察两份 Outbox 均保留；启动 owner 后，两批均得到签名 A2，独立 worker 执行两次，事实/批次/任务完成/回执/worker 审计均为 2。Swift 客户端按真实时间轮询并验证 A2 后释放两份 Outbox。

第三批继续验证手机 store 重开与 owner 重启，最终上述五项计数均为 **3**，FULL 同步为 true；末次 Mac 入库约 **1.275 秒**。签名产品校验、实际 Keychain、SQLCipher 明文哨兵检查及无输出 worker 均通过。结束后五类一次性 Keychain 条目读回 missing，合成仓库、Outbox 和配置均清理成功。

PR #27 最新代码提交 `7f92ccb` 已复审无发现并合并；本次测试的 `main@68a9b8e` 与该审核提交树无差异，可作为本轮远端固定提交的本地依据。平台构建、私网、HTTPS、持久恢复与清理须在远端另行验收。
