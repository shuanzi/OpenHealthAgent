# MC0：基线与实施条件

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：用户确认计划及覆盖范围（D1）。

## 目标与交付

刷新目标机真实条件，给 MC1 提供可以复现的源码、工具链和镜像输入。交付建议为 `docs/deployment/mac_mini_baseline.md`；只记录脱敏事实和阻断项。

## 执行步骤

1. 锁定开发分支基线，记录 Git 状态，保留已有改动；运行现有契约与安全检查。
2. 本地核实 Python/Node/OpenClaw 工具链；核对本轮 iOS 模拟器失败原因，提出修复或替代验证路径。未获相应授权不自动升级 Xcode、安装 runtime 或重启系统服务。
3. 经受控访问只读盘点 Mac mini 的 macOS、FileVault/Firewall、Docker/Compose/ARM64、可用内存/磁盘、端口和现有容器健康情况；旧盘点不作现状证明。
4. 只读核查现有 OpenClaw image 的 version、RepoDigest 和 source lineage；缺 RepoDigest 时，提出从经审核 source 构建并 pin 的路径。不能把 latest 或本地 image ID 当作跨机器可复现发布依据。
5. 核查 LAN TLS 和 Tailscale HTTPS 的可行条件，区分运维 SSH 可达、容器正常、iPhone 可达这三类事实。
6. 把访问不可用、工具链、镜像来源或签名缺口分开记录；不依赖目标机访问的 MC1 本地实现可继续，目标机相关验收保持未完成。

## 范围与禁止项

只读调查和现有验收；不创建目标机目录/网络/容器，不读取或输出 secret 值，不操作既有 OpenClaw 服务，不运行云请求。

## 验收

- [ ] 新盘点有时间、事实来源和限制，未将 2026-07-19 快照写成现状。
- [ ] MC1 的运行时/架构/镜像来源已明确，或将具体阻断项和替代路径写清。
- [ ] iOS 环境失败没有被 skip 后计作测试通过；MC1 合成数据验收可独立执行。
- [ ] D2–D5 的待决项保持可见；不因未选择 Provider 阻断本地 core 容器化。

可用的既有检查包括 `make contract-mirrors`、`make p6-check` 和组件测试。完整 `make test` 需要可用 iOS Simulator；报告必须保留实际 exit status。

下一步：[MC1](MC1_core_containerization.md)。
