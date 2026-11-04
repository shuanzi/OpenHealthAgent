# MC1：Core 容器化与合成数据

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：D1 覆盖本包，MC0 的本地构建输入已明确。目标机不可达不阻断本包的本地实现。

## 目标与交付

建议新增 `deployment/mac-mini/`，提供 ARM64 `ingress`、`health-server`、`openclaw-health-worker` 的 Dockerfile/Compose、非敏感配置示例、secret-file 入口和合成数据 E2E。本包不需要云 API key 或本地模型。

## 执行步骤

1. 先写容器配置、入口路径、secret 缺失和故障恢复的失败测试，再实现最小镜像与 Compose。锁定依赖与镜像来源，不顺手升级业务栈。
2. 为 server/worker 增加 secret 文件读取能力；secret 不进入 Compose environment、command、镜像或日志。worker 使用独立服务凭据，不取得未来 Gateway 的凭据。明确现有 API 所需权限和兼容边界，不新增远程管理 API。
3. Core 使用 `openhealthagent_core` internal network；只有 ingress 发布受限入口，server/worker 不发布宿主机端口。目标机部署时使用原方案预创建 external core network；本地测试使用明确标记的隔离测试网络。
4. ingress 精确允许 healthz、mobile ingest/sync-status 的方法与路径，限制请求大小，拒绝 admin/OpenClaw 路径且不记录敏感 access log。
5. 使用合成 fixture 跑 HMAC ingest → summary/context → 确定性 Today Brief → ack/audit；重复、删除、部分授权、server/worker 重启和 backlog 恢复均需验证。
6. 容器采用非 root、只读 rootfs、最小 tmpfs/能力、资源限制和日志轮转；检查 inspect/config/history/输出不含 secret 或 payload。

## 验收

- [ ] ARM64 镜像和 Compose 可复现；无业务 schema migration，不接管既有数据库。
- [ ] dev/plaintext 只出现在显式合成测试配置；云模式关闭，Provider 调用数为 0。
- [ ] 容器 E2E 与故障恢复通过，健康检查验证应用响应，不能仅检查 running。
- [ ] 未授权路由、超限请求、缺失/失效凭据和敏感信息输出测试均按预期拒绝。
- [ ] 现有 `make p6-check`、相关 server/package 回归通过；iOS 环境缺口单列。

未来统一入口建议为 `make mac-mini-core-check`，当前尚不存在；实现时必须接入真实容器验证，不能只检查文件存在。

本包只在开发/测试环境验证；目标机创建和部署在 [MC4](MC4_target_synthetic_acceptance.md) 执行。下一步：[MC2](MC2_cloud_contracts.md)。
