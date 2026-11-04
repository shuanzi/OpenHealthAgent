# RW0：平台基线与合成部署合同

执行状态见 [STATUS](../../../docs/STATUS.md)。当前先完成 D0–D2 文档整理并汇报，等待用户确认后才恢复 Railway 实施；包级依赖与验收如下。

实现依据：[技术设计](../../../docs/railway_technical_design.md)和[实现方案](../../../docs/railway_implementation_plan.md)。核实 Python runtime lock、进程内防重放限制、readiness 与平台差异，不把设计文档当作已执行证据。

## 目标与交付

将现有本地运行假设转换为可验证的 Railway 合成部署合同。建议交付 `docs/deployment/railway_baseline.md`、`contracts/post_p6_railway_synthetic.md` 及 task-package 合同镜像、配置字段清单和平台差异表；这些文件当前只是规划路径。

## 执行顺序

1. 核对工作区、待集成分支和基线；检查其他 MC0/MC1 worktree 是否有已验证、可复用的实现，保留用户改动，不根据旧文档推断完成状态。只在依赖远端基线时 fetch。
2. 核对已连接 workspace、套餐/付款能力、区域、资源配额、registry/source 权限和 R2/R3。只记录非敏感结论；不读取或输出凭据。
3. 明确首轮 3 服务、1 Volume、单实例/单进程、PORT、DNS、启动顺序重试、healthcheck、非 root/卷权限、资源限制和停机语义。记录哪些平台能力已证实、哪些须 RW2 实测。
4. 明确受控公网路由、HMAC request target 保真、worker 私有 origin、拒绝重定向、凭据隔离、日志/trace/CDN 策略及无模型执行拓扑。环境隔离不冒充服务间网络隔离。
5. 合同只允许全新合成 DB、测试设备身份、显式 test/plaintext 和确定性报告。记录固定 legacy model profile 的兼容含义，不将它当作推理来源，也不在首轮顺手改报告 schema。
6. 核对已有回归入口，运行契约镜像与必要基线检查；当前 iOS 工具链若失败，记录独立缺口。首轮不依赖真实 iOS，不将缺少真机验证计作通过。
7. 列出 secret 来源、配置格式、健康数据不进入构建上下文、固定 commit/镜像部署、费用/停止流程，以及首轮后停点。

## 验收

- [ ] R1 已明确；R2/R3 中影响云部署的内容有值或标为 RW2 的阻断项，本地可执行部分不被无关决定阻塞。
- [ ] 新合同与既有本地/无云合同的适用范围和例外写清；无真实数据、无模型请求、无常开 Mac 依赖。
- [ ] 私有 origin、公网路由、Volume、凭据、日志和初始化方式足以指导失败测试。
- [ ] 无证据的平台能力不计作具备；出口封锁和 production 密钥仍交由后续包解决。
- [ ] 已记录实际基线结果，没有创建或修改 Railway 资源。

下一步：[RW1](RW1_core_packaging.md)。若平台差异会突破已确认范围，先给出具体替代方案再请求裁决。
