---
evidence_id: fm1-fm3-family-agent-automation-2026-12-01
work_packages: [FM1, FM2, FM3]
checked_at: '2026-12-01T13:48:48+08:00'
code_baseline: 084deee0bfbf5a6d0fd96c3f64e462f03655408c
worktree_state: dirty
change_manifest: docs/evidence/fm1_fm3_family_agent_automation_2026_12_01_manifest.json
environment: macOS arm64，codex/family-agent-v1，Python 3.12.13 隔离环境，原生 sqlcipher3
data_class: 合成批次、临时密库、进程内 Relay、回环 TLS、网关与 Webhook 假服务
commands:
  - command: python3 -m pytest services/health-server/tests scripts/test_rw3_private_protocol.py -q --ignore=services/health-server/tests/test_rw4_storage.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python3 -m pytest services/health-server/tests/test_rw4_storage.py scripts/mac_processor_tests/test_desktop_read.py -q
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server:scripts python3 -m pytest scripts/relay_queue_tests -q
    result: PASS
    exit_code: 0
  - command: make contract-mirrors && make docs-check
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅覆盖表列的本地自动化命令。FM1、FM2、FM3 保持 PARTIAL。
  - 本轮复审修复未运行签名 App、真实系统钥匙串、iPhone 真机和快捷指令。
  - 未连接实际 Relay、生产 HTTPS 入口、外部 Agent 或 Webhook 接收方。
---

# FM1–FM3 家庭仓库与 Personal Agent 本地自动化验收

第 3 轮复审的唯一残余 R3-1 已修复。主 Python 回归通过 370 项，RW4 和桌面只读联合回归通过 204 项，Relay 队列专项回归通过 73 项。文档检查、合同镜像和差异空白检查均通过。Python 测试输出有 Starlette TestClient 弃用提示。第 2 轮修复后，RelaySecurity 与 RelayPhone 共 50 项、OpenHealthMac 89 项通过。本轮 Swift 源码无改动，两个构建目录仍已清理。

## FM0 后的契约修订

[FM0 首次文档验收](fm0_family_contract_2026_12_01.md)记录的契约及镜像 SHA-256 为 `7f9e300f4fecd76902fac6721b33f8234e82261fb0e3df78e22fbfc4431002fd`，其[历史清单](fm0_family_contract_2026_12_01_manifest.json)保留原始摘要。前三轮独立审查对照的契约 SHA-256 依次为 `52df4d16c462f5e71f0f6c0b1b2175ee3ca2dc6c515f5ed6c64b74569e74c850`、`dd83cd850066c9f6c51b797bc5ae577e1e2f8bbc4fcd3f59baf775fc00ce96c6`、`c1a597e30398d6a2f77c1ecb4e3e08188b1fe888bb37006186d3a39e93baf3e5`。本次修复后，契约及镜像 SHA-256 同为 `79f25f4c3518d4cc60e0b8df3f1b44065990e688e596ae7005acf6ab3e2e5a91`。相对基线的完整工作树文件摘要见[验证清单](fm1_fm3_family_agent_automation_2026_12_01_manifest.json)。

| 工作包 | 首轮修订与回归 |
| --- | --- |
| FM1 | B3 通过原生 SQLCipher 验证 RW4 首次建库、提交前后中断重入、错误密钥拒绝及重开后保留撤销。N1 验证 v3 按成员、设备及批次 ID 去重，早期 v3 仓库原地迁移保留 A2，同成员双设备共用原始 ID 时可分别幂等入库。N2 验证桌面 status 的成员数据选择及密钥暂停诊断。M6 验证三个旧 profile 及家庭 profile 的 Keychain 模式默认和显式覆盖。[FM1 契约](/contracts/family_warehouse_and_agent_v1.md#fm1-单仓库桌面与运行时) |
| FM2 | M1 验证设备五态和 `pending_action`、管理凭据保护的重试路由、重启后的配对和撤销对账、命令保留与旧撤销命令恢复。管理 CLI 如实显示 202/pending。首轮独立终审通过 iOS 模拟器 `build-for-testing` 和 Swift 测试，本轮 Python 门禁覆盖合成 Relay 与桌面 Wire。[FM2 契约](/contracts/family_warehouse_and_agent_v1.md#fm2-relay-在线签名配对与-ios) |
| FM3 | B2 在绑定通配地址的独立监听上通过本机 TLS 握手，验证 Agent 与桌面路由隔离、可信公开 origin 配置以及 CLI 拒绝非回环 HTTP。M4 验证 Webhook 换地址、切换签名、停用及收窄事件范围时清理或重筛两张队列表。M5 验证 stdio 本地握手、工具定义一致、九个业务工具调用对应 REST 端点、HTTP 错误映射及单次业务审计。[FM3 契约](/contracts/family_warehouse_and_agent_v1.md#fm3-personal-agent-接口) |

## 第 2 轮修复后的回归

| 审查项 | 自动化覆盖 |
| --- | --- |
| R2-1 | 验证已认证的未知代次 404、旧 Relay 缓存 404 及非 JSON 网关 404 的区别。失败撤销用新请求 ID，设备撤销收敛为 200，成员删除收敛为 204。仿真重启后，待删除成员仍出现在管理目录，业务查询返回 404。Mac 工作区测试验证业务切换器排除待删除成员。 |
| R2-2 | 实际入库一笔含不同日期睡眠和训练的合成批次。待合并和冻结重试项收窄到一种类型后，仅携带该类型日期。升级缺少日期归属的旧队列后，收窄操作取消其待发项。 |
| R2-3 | stdio 拒绝 JSON-RPC 外层、params、arguments 和归档 payload 的重复键，也拒绝非法 UTF-8。无效帧均返回 `-32700`，只有随后有效写回到达 REST。 |
| R2-4 | 密钥暂停时，非法或重复 UUID 参数和未知查询键返回 400。合法 UUID 返回 `paused_key` 且无成员入库数据。 |

## 第 3 轮修复后的回归

R3-1 验证通过完整管理验签的未知代次 404 回带协议、固定错误码和原请求三个标识。签名、时间或仓库核验失败时不会返回该响应。实测活动配对成员入库后，回环网关返回通用 JSON 404、字段错误、额外字段和重复键，成员删除始终返回 202，后台对账也保留成员和事实。切回真实进程内 Relay 收到撤销确认后，删除才返回 204。另验证从未激活的代次收到匹配的 `unknown_epoch` 后可结清撤销或成员删除。

早期失败登记若已丢失上传秘密，仍无法重发原登记。新版 Relay 可返回绑定请求的未知代次响应，让 Mac 结清该登记。旧 Relay 和网关若只返回通用 404，Mac 保留待清理状态及本地数据。

## 第 4 轮独立终审与交付清单

第 4 轮独立终审复核 R3-1 及其直接调用链，确认该项关闭，结论为 **0 Blocker / 0 Major / 0 Minor**。终审以实际 Mac HTTP 子进程和回环网关复核 12 种异常响应，均保留待删除成员与合成事实。网关恢复转发后，活动代次收到 200 `revoked`，未登记代次收到匹配的 404 `unknown_epoch`，两者均收敛为 204。

入口文档和运行手册定稿后，交付清单重新记录相对基线的 87 个变更文件及其 SHA-256，证据与清单自身除外。FM0 历史验收记录与清单保留原字节。交付树按该清单逐项核对。

本地自动化和独立复审全程使用合成数据，未访问机主个人健康仓库或本机线上运行中的个人服务。签名真机和实际部署仍需现场验收，工作包状态见 [STATUS](../STATUS.md)。
