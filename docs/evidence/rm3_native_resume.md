---
evidence_id: rm3-native-resume-2026-11-09
work_packages: [RM3]
checked_at: '2026-11-09T09:15:19+08:00'
code_baseline: ae886e5
worktree_state: clean
environment: macOS 27.2 arm64；Python 3.12；SQLCipher 4.20.0；已签名原生 Keychain 与 App Sandbox
data_class: 仅合成数据与一次性测试密钥
commands:
  - command: /tmp/oha-rm1-20261108/bin/python scripts/rm3_native_pipeline.py --native-build /tmp/oha-rm3-sandbox-v4-20261108 --data-parent '/Users/xiquandai/Library/Application Support/OpenHealthAgent/synthetic-warehouses' --report /tmp/oha-rm3-native-20261109-results.json
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 本记录的原生链路通过；整包 R18 的实际睡眠与唤醒另行补测，当前不将进程暂停冒充整机睡眠。
  - 合成客户端代表手机协议；不替代 RM4 当前签名 iPhone、Data Protection 或后台调度验收。
  - 只覆盖本轮实际签名、应用权限和数据目录，不保证其他部署位置自动具有相同隔离。
  - Railway 操作为零，模型调用为零，无真实 HealthKit 数据。
---

# RM3 原生 Keychain 恢复后验收

2026-11-09 用户确认 Mac mini 已就绪后，在 `ae886e5` 的干净工作区复跑原生门禁，命令返回 0。此前的 `SecItem -25308` 已消失；保持原 Keychain 保护，没有放宽访问控制或增加文件回退。[机器结果](rm3_native_resume_results.json)保存源码与三个实际签名产物 hash；[前轮 PARTIAL](rm3_processor.md)保留历史阻断记录。

| 检查 | 实际结果 |
| --- | --- |
| 签名与权限 | 三个执行文件 hash、严格 codesign、实际 owner/worker 访问组和 worker/probe 同权核对通过 |
| 真实 Keychain | 创建、访问、用途隔离、缺失 consumer 时停止领取通过；所有本轮测试项删除并复查不存在 |
| worker 沙箱 | 自身 token 可用；owner key、SQLCipher 文件、直接 helper、Launch Services 重定向通道均拒绝；非沙箱公钥正控通过 |
| 两级确认 | A1 后 Mac 事实/任务/回执表仍为空；实际 owner 入库后返回可独立验证的 A2 |
| 在线与恢复 | 首次在线入库 1.363 秒；同 owner 进程 SIGSTOP/SIGCONT 恢复后 59.436 秒，两者低于 5 分钟目标 |
| 独立 worker | 两批事实对应两个持久任务均完成，完成审计各一次，A2 不等待分析 |
| 数据保护 | 实际 Darwin SQLCipher FULL；可见仓库/relay 文件未出现本轮正文或密钥哨兵，无明文 Inbox，owner/worker 输出为空 |
| 清理 | 本轮进程、临时仓库和 Keychain 项已清理，cleanup_pending=false |

该结果关闭原生存取、R10–R13 接线与在线/进程恢复的阻断。整机睡眠仍按 R18 单独取得系统证据后再判定整包完成，不能因为 GUI 已解锁或进程暂停通过就提前填写 PASS。

随后新增的验收观察器只读取系统 sleep/wake 通知和连续/活动时钟差，不进入 runtime，不主动睡眠或解锁。操作者确认真实睡眠后再记录新报告；本记录不预填尚未发生的结果。
