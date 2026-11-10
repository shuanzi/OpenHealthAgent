---
evidence_id: rm5-execution-kit-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T15:31:29+08:00'
code_baseline: 515fef6fe4affd5153071bd022d094431a095f7a
worktree_state: dirty
change_manifest: docs/evidence/rm5_execution_kit_manifest.json
environment: macOS arm64；Docker 29.8.2 linux/amd64；签名原生 Mac helper；Python 3.12
data_class: 合成数据；一次性凭据；业务模型调用 0；Railway 仅只读查询
commands:
  - command: python3 -m pytest -q scripts/test_rm5_tools.py
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_local_check.py --report /tmp/oha-rm5-local-complete.json
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm2_local_check.py --report /tmp/oha-rm5-rm2-regression.json
    result: PASS
    exit_code: 0
  - command: swift build --package-path packages/relay-security --scratch-path /tmp/oha-rm5-phone-build --product PhoneSyntheticProbe
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_remote_session.py --self-test（原生路径；本机参数见结果）
    result: FAIL
    exit_code: 1
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 原生会话在创建 Keychain 条目时返回 -25308，未进入本轮 SQLCipher/A1/A2/worker 链路；不得用旧 RM4 通过记录替代。
  - 新会话的租约恢复、410/404 重加密及远端重启协调尚待完整运行。
  - 尚未创建、配置或部署 Railway 资源，M01–M11 均无本轮远端运行证据。
  - 只读 rootfs、无出站、镜像层哨兵为本地 Docker 证据；不证明平台构建系统未取得 sealed 值。
  - iPhone 首次解锁前和 Mac 睡眠按用户要求暂缓，RM3/RM4 仍为 PARTIAL。
---

# RM5 执行包本地准备

初始化、探针和队列回归通过；原生会话因 Keychain -25308 尚未通过，**P0 未完成，RM5 为 PARTIAL，未开始部署**。用户已授权[远端计划](../deployment/relay_remote_synthetic_plan.md)中的独立项目、资源、预算和结束回收；本次没有新增收费资源。脱敏结果见[JSON](rm5_execution_kit_results.json)。

## 实现与范围

| 产物 | 作用与边界 |
| --- | --- |
| `deployment/railway/relay/init_volume.py` | 核对项目/环境/服务/卷 ID、名字、真实挂载、空目录和权限；仅调整已核对目录并清空附属组、降权到 10001，再初始化密文队列；无 HTTP 入口 |
| relay Dockerfile / dockerignore | 默认最终阶段仍是 runtime，新增一次性管理脚本；不声明秘密 ARG/ENV，不复制凭据，无 pytest/validation |
| `scripts/rm5_remote_session.py` | 固定 HTTPS、签名/原生源 hash 预检、Keychain/SQLCipher、Swift 客户端、独立 worker、A1/A2、恢复操作与清理 journal；不调用 Railway API |
| `scripts/rm5_boundary_probe.py` / `rm5-probe` 镜像 | 公网/私网 healthz、HMAC、角色、重放、时间戳及路径白名单；独立 probe HMAC；拒绝重定向和不符范围的 origin |
| `scripts/rm5_execution_slots.py` | 独立容器 loopback、生产 RelayApp、真实 30 秒期限、受控 dispatch；不向常规 relay 注入测试逻辑 |
| `scripts/rm5_offline_fixture.py` | 排他锁＋平台身份＋信封 hash/归属/状态校验，只注入一条过期时间；不打入两种部署镜像、不改时钟或生产期限 |
| `scripts/rm5_local_check.py` / `test_rm5_tools.py` | 本地镜像、初始化/离线拒绝用例、实际期限、HTTP 工具和清理失败验证；清理自身临时容器/卷/文件 |

没有改业务 API、密码算法、数据库契约或真实 iPhone App。Mac 文件密钥回退、真实数据、模型调用和旧 RW2 改动均未发生。

## 已观察结果

- **13 项工具测试通过**：origin 范围、健康响应不符不能 PASS、不跟随重定向、空会话不能算完成、清理失败保留恢复 journal。
- **13 项初始化检查通过**：正确空卷初始化、降权重开、重复拒绝，以及错误项目/资源/仓库/队列身份、未知文件、symlink、半初始化、缺挂载、只读卷、错误 UID 拒绝。
- **离线夹具专项通过**：业务锁占用拒绝、错误 hash 拒绝、非 committed 记录不能老化回执、正确注入后的正常 sweep 删除。测试时间为注入，非自然经过 30 天。
- **真实 30 秒探针通过**：约 30.047 秒四个响应返回 503；执行仍占四个名额，下一请求 429，healthz 200。受控任务释放后名额归零，新请求进入鉴权并返回预期 401。范围是独立本地探针，不是 Railway 或真实数据库慢写。
- **44 项 RM2 回归及实际容器流程通过**：请求头/body 约 15 秒期限、31 个慢头连接下探针、裸 query/大头拒绝、持卷重启后 nonce/A1 保留、claim/A2/重复回执、唯一 runtime、双栈、队列一致性、空日志、内部网络出站拒绝和清理。
- 两种本地镜像均检查构建日志与配置/文件层；未检出合成上下文哨兵、测试 HMAC 或私钥模式。不能据此证明平台构建隔离，正式私有固定 digest 与无密钥构建仍待验收。

## 原生预检与当前停点

旧 PhoneSyntheticProbe 早于当前源码，被新脚本拒绝；随后从当前源码重建成功。签名 Mac helper/worker 的源码 hash、可执行文件 hash、codesign 和 entitlement 检查已通过；真正创建合成 Keychain 条目时返回 **-25308**，没有降级到文件钥匙串或普通 SQLite。

失败处理逐项删除本轮拟创建的 Keychain ID，并读回 -25300；临时配置及公开 journal 已删除，清理结果 PASS。用户已收到本机登录解锁的就绪请求，不涉及锁屏、睡眠或重启。需要本机就绪后从新随机 scope 重新跑整个会话及恢复项，再完成 PR 审查，才能冻结部署 SHA。

Railway 只读复核发现实际项目上限为 2（不同于先前公开套餐表），现有 1 项目；余额约 $4.863，Edge Rules 配额 0，workspace 容器用量 hard limit 未设置。详细限额、平台控制差异与后续配置见[执行计划](../deployment/relay_remote_synthetic_plan.md)。当前没有新项目、新卷、域名或密钥登记，6 小时远端计费窗口尚未开始。

## PR #27 审查修复续报

审查发现新会话传给 Swift 的 `now` 同时用于轮询和 HMAC 签名；404 恢复快进超过 300 秒会被真实 relay 拒绝。已删除本脚本所有时钟快进，A2/410 等待真实轮询，404 等待真实 15 分钟缺失窗口（最多预留 18 分钟）；不改生产签名容差或手机业务逻辑。会话剩余时间不足则提前拒绝该项。

修复后工具测试 **15 项通过**，新增覆盖真实签名时钟及剩余窗口门禁；文档/合同镜像和差异格式检查通过。原生 Keychain 尚未恢复，不能据工具测试宣称完整链路通过。原始 manifest 保留历史值，修复对应[新 manifest](rm5_execution_review_fix_manifest.json)和[结果](rm5_execution_review_fix_results.json)。
