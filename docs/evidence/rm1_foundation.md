---
evidence_id: rm1-native-foundation-2026-11-08
work_packages: [RM1]
checked_at: '2026-11-08T10:52:00+08:00'
code_baseline: ec0355b75098ddb0dfc47d8c4c0cb765abcb5c42
worktree_state: dirty
change_manifest: docs/evidence/rm1_foundation_manifest.json
environment: macOS 27.2 arm64；Xcode 27.2 / Swift 6.4.2；Python 3.12.13 独立虚拟环境；原生 SQLCipher 4.20.0 community
data_class: 公开 RFC 测试向量与一次性内存合成 key；模型调用 0；Railway 操作 0
commands:
  - command: PYTEST_ADDOPTS=--collect-only PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python scripts/rm1_local_check.py --report docs/evidence/rm1_foundation_results.json
    result: PARTIAL
    exit_code: 2
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make health-server-check
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 当前有效 Mac codesigning identity 为 0；Data Protection Keychain 原生调用返回 -34018。不能把 R03 或 RM1 整包记为通过。
  - 签名 app 打包路径已实现并测试控制流，缺有效签名/profile 的真实正向运行证据；实际锁定/解锁亦未核实。
  - Swift 的 iOS 17 simulator target 类型检查不是签名真机执行；没有修改或运行 HealthKit App。
  - 本轮尚未接入 relay 队列、可信入库事务、运行 profile 或手机 Outbox；两级回执仅验证密码绑定，不证明实际入库提交。
  - DB/WAL 哨兵检查不覆盖 SHM/文件大小等元数据；公开向量不是运行密钥，不宣称 Secure Enclave 保护。
---

# RM1 原生密码与存储基础验收

PR #18 已确认合并，本地 main 快进到上述基线；本任务在 `codex/rm1-crypto-foundation` 开发。其他 worktree 的 iOS 工作保持独立。用户授权 RM1–RM4 连续本地实现及阶段 PR/审查/修复/合并；未获得 Railway 部署、真实数据或模型调用授权。

**结论：PARTIAL。** R01/R02/R04 通过，R03 被实际签名条件阻断。基础库修复完成不等于 RM1 整包完成，不自动合并越过验收，也不开始 RM2–RM4。

## 完成内容与变更

- [Python 密码模块](../../services/health-server/health_server/relay_crypto.py)与 [Swift RelaySecurity](../../packages/relay-security/README.md)：固定 HPKE base 组合、JCS、设备签名、Mac 入库回执绑定与配对校验；模块独立，未改动既有服务行为。
- [固定公开向量](../../fixtures/relay_rm1_vectors.json)及兼容镜像、[Mac 专用依赖锁](../../deployment/local/relay-mac/requirements.lock)。Swift 使用系统 CryptoKit/JavaScriptCore/Security，无自制 HPKE/Ed25519。
- 原生 Keychain 适配器按仓库/用途/key_id 隔离，WhenUnlockedThisDeviceOnly、不同步、无 UI 解锁和 env/文件回退。新增只写新 key，不能覆盖既有 key；原生探针只创建/删除本轮随机测试项。
- [专项 gate](../../scripts/rm1_local_check.py)、独立测试入口和[运行说明](../deployment/relay_mac_local.md)。普通 requirements-dev.txt / make test 不额外收集需要 SQLCipher 的 RM1 原生测试。
- 根合同及镜像澄清 CryptoKit 签名随机性、配对公钥校验和 JCS 原生数字拒绝；状态、导航、工作包及架构入口同步。

完整变更文件与 SHA-256 见 [manifest](rm1_foundation_manifest.json)，结构化结果见 [运行回执](rm1_foundation_results.json)。

## 本轮证据

| 项 | 实际结果 | 边界 |
| --- | --- | --- |
| R01 | Swift XCTest 7 项与 Python 54 项专项通过；RFC 9180 固定密文双方解密、Python 固定封装；RFC 8032 Python 固定签名与 Swift 验签；新生成 key 双向加密/解密/回执验签 | Swift 不控制 HPKE 随机源；随机封装直接比较 enc。CryptoKit Ed25519 签名可随机化，比较正文并交叉验签，不要求签名字节一致 |
| R02 | 字段/版本/身份篡改、错误 key、撤销和错回执绑定拒绝；拒绝签名密钥复用、全部小阶点和非规范 y；两端拒绝单位元公钥伪造 A2 | 仅验证密码基础层，实际提交/Outbox 清理仍属 RM3/RM4 |
| R03 | 注入锁定/丢 key/错误身份/重复等拒绝；原生调用实际返回 OSStatus -34018 | 未通过原生正向；不以 mock、ad hoc 签名或文件钥匙串替代 |
| R04 | 原生 SQLCipher FULL/WAL；先扫非空 WAL，再 checkpoint(TRUNCATE) 后主库增长且样本可读，主库/WAL 无哨兵；普通 SQLite 和错误 key 拒绝；新 Python 进程正确 key 重开成功 | key 仅在内存及测试子进程匿名 stdin pipe；未从 Keychain 取得真实 DB key |
| Gate 自检 | 故意设置 PYTEST_ADDOPTS=--collect-only，runner 仍实际执行全部 54 项；JUnit 校验四个模块均有执行、无跳过 | 任何测试失败或模块缺失不写 PASS；只有 -34018 分类为签名阻断，其余原生 Keychain 故障为 FAIL |
| iOS 兼容 | 使用当前 SDK 对 arm64 iOS 17 simulator target 类型检查成功 | 不代表 iOS 17 运行时或当前签名真机通过 |

普通 health-server 开发依赖环境 226 项回归通过，无跳过；保留 1 条上游 Starlette/httpx 弃用提示。文档校验覆盖 119 份 Markdown、719 个本地链接、17 对镜像；检查器 33 项及 P0/P6 静态检查通过。本轮未运行旧 iOS App/OpenClaw 全套，相关实现未改动。

## 审查与修复

两名只读审查者分别核对协议/密码边界与验证/依赖边界。首轮发现的公钥复用/弱点、原生大整数舍入、ad hoc 探针不可复跑、仅收集假通过、checkpoint 漏扫及随机封装断言不足已修复，并加入对应回归。签名探针入口对**本次刚构建产物**打包签名，不接受未知外部 probe 冒充本次代码。

协议复审已关闭原问题，独立运行 46 项 crypto/interop 测试通过；补充核对有限 binary64 极值、小数及嵌套不同 Unicode 码点的键，未发现剩余可执行缺陷。验收脚本还将必跑模块固定登记，并将原生解锁态存取与 R03 完整门槛拆开：即使前者成功，也保留物理锁定/恢复待验收。代码审查通过不替代原生签名验收。

## 未完成项与停点

完成上述验收时，本机无有效 Mac 开发签名身份，且尚未收到用户对签名或合成例外路径的选择；当时保持原保护与阻断。后续选择见下文，不改写本轮运行结果。签名指纹/entitlements/profile 的复跑参数见运行说明，资料不提交仓库。

RM2–RM4 暂停在 RM1 的依赖门槛。未配置/部署 Railway，未访问模型、未读取真实 HealthKit 或个人仓库；未触碰禁止范围。临时 gate 构建和 SQLCipher 测试目录随运行删除；没有创建可用真实配对材料，也没有清理既有云端或本地用户资源。

## 后续决定：保留原 Keychain 保护

2026-11-08 用户明确选择“保留原保护，补齐签名后再完成 Keychain 验收”。不采用文件钥匙串例外；R03 继续因签名条件阻断，RM1 为 PARTIAL，PR #19 保持草稿，RM2–RM4 等待 RM1 门槛。本次只读复核 `security find-identity -v -p codesigning` 仍得到有效身份数量 0，未重新执行或改写上述运行回执。

[运行说明](../deployment/relay_mac_local.md#补齐签名条件)已补充身份、profile、entitlement 的准备步骤与后续原生锁定/恢复验收条件。没有安装或创建签名资料，没有调用模型、读取真实健康数据或配置/部署 Railway。
