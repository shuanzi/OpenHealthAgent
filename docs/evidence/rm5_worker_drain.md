---
evidence_id: rm5-worker-drain-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T16:33:00+08:00'
code_baseline: 67d00afec62d04f182d59e81c15b6036871d5bdf
worktree_state: dirty
change_manifest: docs/evidence/rm5_worker_drain_manifest.json
environment: macOS arm64；Python 3.12.13；当前签名 Mac Keychain helper；Swift 合成客户端
data_class: 合成数据；一次性 Keychain scope；业务模型调用 0；未创建 Railway 资源
commands:
  - command: python3 -m pytest -q scripts/test_rm5_tools.py
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_remote_session.py --self-test（连续排入两批后执行 worker；实际签名产物与客户端路径留本机）
    result: FAIL
    exit_code: 1
  - command: make docs-check（项目 Python 3.12 环境）
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 19 项工具测试通过；最新双批次原生重跑在 Keychain 创建阶段返回 -25308，未执行主链路。
  - 本轮先前原生顺序链路 PASS 仍是有效历史结果，不能代替本次连续双批次补测。
  - 尚未创建或部署 Railway；M01–M11 仍未远端运行。
---

# RM5 连续批次 worker 修复与补测

[PR #27](https://github.com/shuanzi/OpenHealthAgent/pull/27)审查指出：连续 `queue` 两次再 `run` 时，原脚本只执行一次 `once` worker，第二个任务尚未完成就比较总计数，导致验收脚本误报。生产 worker 每次只处理一个任务的行为没有问题。

`rm5_remote_session.py` 现按实际尚未完成的任务数执行 worker，每轮必须观察完成数增加一；已有任务全部完成时不再启动额外 worker。新增未完成 2/1/0 个任务以及 worker 无进展时拒绝的测试，共 **19 项通过**。self-test 改为连续两批后处理，再增加第三批验证重开恢复。

实际签名重跑两次均在创建新合成 Keychain 条目时返回 **-25308**，详见[脱敏结果](rm5_worker_drain_results.json)。清理均 PASS，无遗留合成条目或数据目录。系统控制台状态与受保护密钥可访问性不是同一个证据；不因控制台显示解锁而把 Keychain 拒绝判成通过，不增加文件密钥或明文 DB 回退。

本轮此前两批顺序运行的实际 Keychain、SQLCipher、A1/A2、worker 和重开恢复已[通过](rm5_native_preflight.md)，保留原始证据。本次补测必须在实际 Keychain 恢复后完成，才能冻结部署版本。原 RW2 的两个服务、原卷、deployment ID 和无 staged changes 状态已重新读回，均未改变；新 Railway 资源数仍为零。
