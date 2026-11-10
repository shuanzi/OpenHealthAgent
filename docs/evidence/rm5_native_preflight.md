---
evidence_id: rm5-native-preflight-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T16:11:40+08:00'
code_baseline: df250d485397db97e2798a26950bda7772c82cca
worktree_state: dirty
change_manifest: docs/evidence/rm5_native_preflight_manifest.json
environment: macOS arm64；Python 3.12.13；签名原生 Keychain helper/worker；Swift 合成客户端；loopback relay
data_class: 合成数据；一次性 Keychain scope；业务模型调用 0；Railway 只读
commands:
  - command: python3 scripts/rm5_remote_session.py --self-test（输出 /tmp/oha-rm5-session-distinct-20261110；签名与客户端路径留本机）
    result: PASS
    exit_code: 0
  - command: python3 -m pytest -q scripts/test_rm5_tools.py
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅覆盖本地原生预检，不是 RM5 整包或远端部署结果。
  - 本次未跑租约到期、410/404 恢复、平台构建和真实 iPhone HTTPS；分别按远端矩阵记录。
  - iPhone 首次解锁前及 Mac 睡眠继续暂缓。
---

# RM5 原生预检恢复

本机就绪后，实际 Keychain、SQLCipher、Swift 客户端 → 本地 relay → Mac 入库/A2 → 独立签名 worker 的完整主链路及重开恢复通过，[脱敏结果](rm5_native_preflight_results.json)状态 PASS、清理 PASS。旧 -25308 失败及当时证据保留在[执行包记录](rm5_execution_kit.md)，不改写成通过。

首次重跑的第一批已完整通过，第二批断言发现验收夹具给两个不同批次用了相同 source/metric/time 窗口；事实层按既有规则合并为一份事实，而协议批次和回执各为两份。已仅调整合成时间窗口，未改业务去重规则；同时记录 worker 前后计数和脱敏退出状态，避免再次把夹具误判当作业务失败。

修复后两批均观察到 A1 时 Outbox 保留、Mac 未新增事实；启动 owner 后分别核验签名 A2，启动独立 worker 完成任务，等待手机真实轮询，再观察 Outbox 文件删除。重开手机 store、重启 owner 后，最终事实/批次/已完成任务/回执/worker 完成审计均为 **2**，FULL 同步为 true，worker 退出 0 且无输出。末次在线入库耗时以 JSON 实测为准，小于 5 分钟。

本次使用当前源码重建的 Swift 客户端，签名 helper/worker 的源 hash、二进制 hash、codesign 及 entitlement 均核对。仓库文件未检出合成明文哨兵。退出后仅删除本轮五种用途的 Keychain ID，读回 -25300，并删除合成仓库、Outbox 和临时配置；没有原生文件密钥或明文 DB 回退。

15 项工具测试保持通过。初始化、离线夹具、两种镜像和 44 项队列回归未受此次合成时间窗口修复影响，沿用同轮已记录结果。真实 30 秒名额探针仍是独立本地容器证据；远端结果需另行记录。
