# 0003：RW4 加密仓库与本地合成范围

2026-11-07 用户确认并授权本地合成实现：Railway 服务级 sealed variable 托管 DB key；健康正文仅在加密仓库持久化、摘要按需生成；首版无在线换钥与备份恢复。保持零模型调用，暂不部署 Railway。

本决定仅补充[Railway 范围](0001-railway-post-p6-scope.md)和[双入口决定](0002-railway-dual-entry-monolith.md)。平台、部署管理员及 health-server 运行进程处于可信边界。运行时 env key 是原本地 WP1 禁止 env key 的云端例外；固定镜像构建不持有 key，worker/接收器不持有 DB key，也不挂健康卷。密钥丢失会失去历史数据；先停用、受控删除，再在新卷创建空仓库。

已实现 profile 的名称为 `railway-secure-synthetic`，仅允许 test，SQLCipher/身份/挂载缺失拒绝。本地随机 key 注入只模拟未来 sealed 配置，不证明 Railway 平台或当前生产环境已采用它。标准明文合成 profile 和本地 MVP 保留各自用途。

详细行为以[云仓库安全合同](../../contracts/post_p6_cloud_storage_security.md)为准；规划与取舍见[技术方案](../railway_storage_security_proposal.md)，执行结果和停点见 [STATUS](../STATUS.md)。本轮不改变真实数据、模型、发布、平台删除、收费和真机验收的进入条件。
