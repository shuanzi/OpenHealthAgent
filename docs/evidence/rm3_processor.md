---
evidence_id: rm3-local-processor-partial-2026-11-08
work_packages: [RM3]
checked_at: '2026-11-08T23:34:33+08:00'
code_baseline: a5389d13c6806b48b6c9eb4954e7ea97821213dc
worktree_state: dirty
change_manifest: docs/evidence/rm3_processor_manifest.json
environment: macOS 27.2 arm64；Python 3.12；原生 SQLCipher 4.20.0；Swift 6.4.2；现有开发签名
data_class: 仅合成数据与一次性密钥；模型调用 0；Railway 操作 0
commands:
  - command: PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests scripts/relay_tests/test_rm1_runner.py
    result: PASS
    exit_code: 0
  - command: swift test --package-path packages/relay-security --scratch-path /tmp/oha-rm3-build-20261108
    result: PASS
    exit_code: 0
  - command: scripts/rm3_build_native.py（使用本机已有身份/profile，输出独立 v4 构建）
    result: PASS
    exit_code: 0
  - command: /tmp/oha-rm1-20261108/bin/python scripts/rm3_native_pipeline.py --native-build /tmp/oha-rm3-sandbox-v4-20261108 --data-parent '/Users/xiquandai/Library/Application Support/OpenHealthAgent/synthetic-warehouses' --report /tmp/oha-rm3-native-v4-results-20261108.json
    result: FAIL
    exit_code: 1
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 当前首个真实 SecItemAdd 返回 -25308；本轮完整原生 A2、沙箱访问和独立 worker 门禁尚未运行到完成。
  - 单元/故障注入采用明确的内存 key provider；SQLCipher 为原生 Darwin，不能将其等同于 native Keychain 成功。
  - 进程退出/时间推进不等于整机睡眠或底层突然断电；实际睡眠和在线计时仍待完成。
  - 不安装常驻 LaunchAgent，不配置或部署 Railway，不替代当前签名 iPhone 或发布门槛。
---

# RM3 Mac 处理器验收进展

RM3 尚未完成。原子入库、A2 恢复、持久任务、本机鉴权 API、独立原生 worker 和签名构建已有实现，实际 Keychain/沙箱组合门禁被 `SecItemAdd -25308` 阻断。保留原保护要求，不以屏幕锁定标记、无文件权限声明或静态 entitlement 检查代替实际系统结果。[机器结果](rm3_native_partial.json)绑定本轮源码和三个签名执行文件 hash，入口见 [runbook](../deployment/relay_mac_processor.md)。

| 范围 | 已观察的证据 | 仍待验证 |
| --- | --- | --- |
| R10 | 真正子进程在 SQLCipher 提交前后退出；事实、幂等、任务和回执材料同时回滚/保留，提交后签 A2；最终 key 复查期间租约失效会回滚 | 新签名 owner 通过真实 Keychain 完整运行 |
| R11 | relay 保存 A2 后模拟丢回复、重试幂等；401 丢弃失效 pending，重领不重复事实；原始回执密钥恢复后可继续 | 原生 HTTP 全链路的 A2 与在线计时 |
| R12 | 同 batch 新 envelope 返回原 commit；正文冲突拒绝覆盖；错 receipt key 值不能写入不可用回执 | 原生签名构建复跑 |
| R13 | worker 持久 lease、失败/过期重试；任务结果精确类型核对；错误/缺失/撤销 worker token 不影响 owner 入库；实际构建签名和组一致性通过 | 沙箱内真实 worker token 正向，owner key/DB/helper 两种启动路径负向；独立 worker 完成任务 |
| R18 | 断网八小时后恢复的明确时间推进测试；拒绝发生时不领取、不缓存库连接；慢滴流总体超时后子进程退出并关闭 socket；旧 claim 不跨拒绝恢复使用 | 真实原生暂停/恢复、实际睡眠/唤醒及小批次 5 分钟目标计时 |

本轮专项共 57 项通过；另有 RM1 验收入口回归 10 项、Swift 基础库 8 项通过。此前在同一 RM3 分支上，针对 `ingest_batch(connection=...)` 的普通 health-server/RW3 回归 226 项已通过；后续没有改变该接线。普通测试不新增 SQLCipher 安装要求。

原生构建使用已授权签名。当前三个包的可执行文件 hash、严格 codesign、实际 owner/worker 组与 probe 权限一致性都通过检查；首个创建操作仍被系统拒绝，所以程序按 FAIL 退出。已尝试删除并查询本轮全部随机 key_id，均确认不存在；`cleanup_pending=false`。没有把“签名成功”改写成“Keychain 成功”。

在独立、无密钥的 Launch Services 探索中，非沙箱正控能够启动 helper 并收到空请求拒绝；相同源码的沙箱进程没有得到重定向文件或 helper 响应。这只帮助选择正式负向检查，不替代完整 R13。正式 gate 已加入公钥动作正控/负向、实际签名权限核对和清理记录预写，尚待系统密钥可用后执行。

复审发现的 worker 凭据冲突影响 owner 重启、错误 JSON/framing、无限慢滴流、旧租约、错回执 key、证据错绑和清理诊断覆盖问题已补修与针对性测试。最终复核关闭了路径大小写、相对构建路径、优化模式跳过断言及实际部署目录复验入口四项发现；原生结果仍为 PARTIAL。失败报告会覆盖旧 PASS，保留原始 OSStatus；清理失败另列状态并留下只有标识的本机恢复清单。

主要变更为 `mac_*` 模块、SQLCipher 扩展 schema、Swift bridge/worker/probe、原生构建/验收与 LaunchAgent 生成脚本；新增回归覆盖真实事务和网络故障。当前启动代理只生成，未安装。私钥/数据库正文未写入仓库文档，本轮模型调用与 Railway 操作为零，其他 iOS worktree 未改动。

待受保护密钥访问恢复后完成原生 gate，并补齐 R18 条件证据。RM3 完整验收及 PR 审查通过后才合并并开始 RM4；当前不标记整包 DONE、不自动推进依赖阶段。
