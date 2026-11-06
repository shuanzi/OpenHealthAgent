# RW0：平台基线与合成部署合同

执行状态见 [STATUS](../../../docs/STATUS.md)。本次仅更新单体双入口＋独立 worker 的设计与工作包；完成后汇报，等待用户确认才开始 Railway 实施，D3 暂缓。包级依赖与验收如下。

实现依据：[技术设计](../../../docs/railway_technical_design.md)和[实现方案](../../../docs/railway_implementation_plan.md)。核实 Python runtime lock、进程内防重放限制、readiness 与平台差异，不把设计文档当作已执行证据。

## 目标与交付

将现有本地运行假设转换为可验证的 Railway 合成部署合同。建议交付 `docs/deployment/railway_baseline.md`、`contracts/post_p6_railway_synthetic.md` 及 task-package 合同镜像、配置字段清单和平台差异表；这些文件当前只是规划路径。

## 执行顺序

1. 核对工作区、待集成分支和基线；检查其他 MC0/MC1 worktree 是否有已验证、可复用的实现，保留用户改动，不根据旧文档推断完成状态。只在依赖远端基线时 fetch。
2. 核对已连接 workspace、套餐/付款能力、区域、资源配额、registry/source 权限和 R2/R3。只记录非敏感结论；不读取或输出凭据。
   - 核实实际套餐是否包含 Edge Rules、是否还有功能开关。对照目标环境中 health-server 的规则编辑器，记录套餐上限、已用与剩余额度，另记当前启用条数。配额以实际套餐和平台读数为准。[Railway 配额说明](https://docs.railway.com/networking/edge-rules#review-limits-and-validation)
   - 若尚无服务或公网域名，或权限不足以查看，写明原因并转交 RW2 回读。RW0 不为查数创建服务、绑定域名、开启功能或升级套餐。
3. 明确首轮 2 服务、1 Volume、server 单进程双监听、一次初始化、公共/内部端口、域名 target port、DNS、整体失败/退出、healthcheck、非 root/卷权限、资源限制和停机语义。记录哪些平台能力已证实、哪些须 RW2 实测。
4. 明确两套独立注册路由、HMAC 原始字节、worker 私有 origin、拒绝重定向、凭据及日志/trace/CDN 边界。核实公共准入、流式 body 上限、同步业务有界执行和 HTTP 解析层 header 缓冲/期限的实际实现；平台分钟级时限不代替 15 秒 header 门槛。共享进程不冒充隔离，私网不免鉴权。
5. 合同只允许全新合成 DB、测试设备身份、显式 test/plaintext 和确定性报告。记录固定 legacy model profile 的兼容含义，不将它当作推理来源，也不在首轮顺手改报告 schema。
6. 核对已有回归入口，运行契约镜像与必要基线检查；当前 iOS 工具链若失败，记录独立缺口。首轮不依赖真实 iOS，不将缺少真机验证计作通过。
7. 列出 secret 来源、配置格式、健康数据不进入构建上下文、固定 commit/镜像部署、费用/停止流程，以及首轮后停点。

## 验收

- [ ] R1 已明确；R2/R3 中影响云部署的内容有值或标为 RW2 的阻断项，本地可执行部分不被无关决定阻塞。
- [ ] 基线记录了套餐权益、配额来源和待回读项。合成部署合同写明首轮目标为 0 条启用的自定义规则，同环境直连 8080 的 mobile 请求也须通过应用侧 HMAC 与防重放检查。
- [ ] 新合同与既有本地/无云合同的适用范围和例外写清；无真实数据、无模型请求、无常开 Mac 依赖。
- [ ] 两端口与公开映射、两套路由、Volume/凭据/日志、一次初始化、双监听故障联动足以指导失败测试。
- [ ] 原 ingress 防护已逐项分配到公共应用、HTTP 解析层和平台；header 控制的实现方式明确，无法满足时有具体待裁决差异，不删除验收。
- [ ] 无证据的平台能力不计作具备；出口封锁和 production 密钥仍交由后续包解决。
- [ ] 已记录实际基线结果，没有创建或修改 Railway 资源。

下一步：[RW1](RW1_core_packaging.md)。若平台差异会突破已确认范围，先给出具体替代方案再请求裁决。
