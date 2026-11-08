# RW4：云仓库加密、凭据与删除

> 原 RW4 包仍为部分验收，远端实施暂停；后续走 [0005](/docs/decisions/0005-railway-ciphertext-relay-mac.md)和 [RM 工作包](../relay_mac/README.md)。本包未满足的原条件保持待验收，不因拓扑变更标为整包完成。

执行状态与本轮停点见 [STATUS](../../../docs/STATUS.md)。具体选项、源码缺口及实施顺序见[云仓库安全方案](../../../docs/railway_storage_security_proposal.md)。用户已确认三个关键取舍并授权本地合成实现，范围见[已接受决定](../../../docs/decisions/0003-railway-encrypted-synthetic-storage.md)；暂不部署 Railway；本包验证使用合成数据和确定性 worker，零模型调用，D3 暂缓。

## 目标与交付

补齐接收真实健康数据前的云端安全条件。以 [WP1](../WP1_production_security_hardening.md) 的行为要求为基础，新增明确的 Railway 存储安全合同及镜像、失败测试和运维手册，不把 Mac Keychain/本机删除方案原样搬到 Linux 容器。

## 编码前需要确定

- SQLCipher driver、Linux 构建来源与版本，DB/WAL/派生文件各自的保护范围。
- DB 密钥的生成、存储、注入、权限、轮换/不支持轮换时的限制、失效和删除；平台/管理员信任边界。sealed variables、外部密钥服务或其他方案先比较，再明确批准的方案，不自行选用 KMS。
- 真实数据使用全新环境/卷；首轮合成明文库不直接升级为生产库，不自动迁移本机个人数据库。
- `disconnect`、iOS 本地 bridge 数据删除、服务端凭据撤销、云仓库删除的不同效果和失败恢复。无服务器配对 endpoint 的现状不能靠公开一个任意管理 API 绕过。
- DB/WAL/SHM、Inbox、审计、平台日志、可选备份及底层保留副本的删除/保留说明。继续不提供产品备份/恢复能力；平台副本无法立即删除的部分如实说明。
- 真实数据前复审公共/内部双入口同进程共享内存、资源和 DB 密钥的边界，复验路由/入站控制；不能用双端口宣称独立安全域。
- 数据流和 iOS 同意文案须说明 Railway 托管；模型外发另行同意。更新旧“仅本地/无云”的产品说明适用范围。

## 实施与验收

按 RW4-A 合同 → RW4-B 加密存储 → RW4-C 数据与凭据 → RW4-D 删除与说明 → RW4-E 合成验收推进，各步交付及失败用例见[实施顺序](../../../docs/railway_storage_security_proposal.md#6-实施顺序与验收)。新增云端合同明确接受的信任边界；不得把草案中推荐的 sealed variable 当成原 WP1 已批准的本地密钥方案。

1. 合同确认后实现加密连接和密钥加载；错误/缺失密钥、driver 缺失、存储不可用均 fail closed。
2. 用实际 driver 和重启/重部署测试证明加密能力；production 明文在任何 allow flag 下仍拒绝。派生 Markdown 不因 DB 加密就被视为已加密。
3. 实现/复验 iOS pairing secret 删除 UX、服务端凭据撤销和云端受控删除流程；旧凭据不能继续写入，审计随仓库删除的后果明确。
4. 验证日志、平台配置和恢复失败路径；形成真实数据进入条件清单。

本轮后续采用 [0004 Trial 私有源码构建例外](../../../docs/decisions/0004-rw4-trial-source-build-exception.md)：保留仓库私有，从固定审核 SHA 构建并关闭自动部署；仅限合成数据和一次性 key，正式私有固定 digest 镜像与无密钥构建目标不变。具体四服务/两卷配置与预算见[远端准备](../../../docs/deployment/rw4_remote_readiness.md)。当前先完成本地准备，远端须在汇报后确认。

RW4-E 新增验收项：

- 默认源码构建最终产物为 runtime，validation 不部署；Dockerfile 不声明/读取密钥 ARG/ENV，凭据文件不复制。合成哨兵扫描构建日志、配置/历史及各可取得文件层，包含被后层删除的文件；缺少远端层证据不能用本地重建替代。
- 一次性初始化校验项目/环境/服务/卷/挂载及 server 仓库 UUID，在实际 root 新挂载上降权创建；旧库、重复、错身份、symlink、未知文件、缺挂载/只读卷拒绝，失败不改已有内容，不自动进入业务。
- 回读实际 Trial 余额/配额，独立项目 4 服务/2 卷，Edge Rules 暂缓；固定 SHA 与关闭自动部署须有平台回读。
- 分别记录功能链路、数据保护行为、构建隔离限制。sealed 会提供给 builds 和 deployments，正式无密钥构建条件本轮不算通过；平台不可观察保留、当前签名 iPhone 等继续待验收。

本地验收覆盖真实 driver、DB 外健康正文、重启防重放与撤销状态、删除中断和资源 allowlist。通过后核实独立远端环境的费用、卷及密钥注入条件，分别记录重部署和平台删除保留证据；当前签名 iPhone 的删除交互与真实数据进入决定保留独立验收，缺失时不能宣称整个包通过。

- [ ] 本包所有云端架构决定明确，SQLCipher/密钥/删除测试有执行证据。
- [ ] 未将平台磁盘加密当成 SQLCipher，未将代码回滚当成数据恢复。
- [ ] 未导入真实数据、未调用模型、未宣称 Private Beta READY。

完成本包仅满足 RW6 的部分进入条件，不自动授权真实数据上传。
