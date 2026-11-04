# MC4：目标机合成数据联调

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：MC0 目标机条件就绪、MC1–MC3 通过，D1 覆盖目标机部署，D3 的真实调用预算/政策已确认；验证 iPhone HTTPS 入口时还需 D4。

## 目标与交付

将已验证 ARM64 镜像部署到 Mac mini，用纯合成数据证明实际 server/worker/Gateway/proxy 与唯一真实 Provider 可用。交付脱敏 deployment manifest、端到端与负向探针结果、回滚记录。

## 执行步骤

1. 部署前重新核对目标机端口、资源、现有 OpenClaw 和 image digest；保留旧服务对照。使用已审核镜像/Compose，不在目标机从未审查工作树临时构建。
2. 创建专用最小权限目录、原方案 external core network 和分角色 secret；API key 由用户通过受控渠道配置，不进入聊天、Git 或命令参数。
3. Compose config 校验通过后只启动 OpenHealthAgent 服务；执行网络、端口、应用健康、secret-leak 与方向性检查。
4. 从另一台受信设备验证入口只开放允许路径；HTTP synthetic core smoke 与 iPhone HTTPS 可用分别记录，不将前者计作后者通过。
5. 在确认预算内用合成 context 发起唯一 Provider 请求，记录脱敏 request/状态/provenance 和审计；云连通、最小化、用户输出和受控报告分别验收。
6. 测试 server/worker/Gateway/proxy 重启、断开 Provider、凭据失效与积压恢复；本地入库不中断，不自动切换第二 Provider/模型。
7. 验证只更新本项目、schema 兼容的镜像回退路径；不删除数据卷，不操作既有 existing-project 生命周期，完成旧服务回归对照。

## 验收

- [ ] 目标机部署版本、digest、Compose hash、网络成员和健康探针有实测证据。
- [ ] 实际 Provider 合成请求成功且可追溯，预算和无 fallback 边界有效。
- [ ] 原方案正负向探针、重启恢复和既有 OpenClaw 回归通过。
- [ ] 没有真实健康数据、既有 DB 自动迁移或敏感内容外发；dev/plaintext 仅用于隔离合成测试。
- [ ] 若目标机不可达或 Provider 条件不满足，保留明确未完成项，不以本地/mock 结果代替本包验收。

通过后仅证明合成数据部署链路可用。下一步：[MC5](MC5_personal_data_acceptance.md)，需要额外的数据与安全前置条件。
