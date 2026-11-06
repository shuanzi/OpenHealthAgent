# RW3：通用 API、Skill、Markdown 与 Webhook

执行状态见 [STATUS](../../../docs/STATUS.md)。本次仅更新单体双入口＋独立 worker 的设计与工作包；完成后汇报，等待用户确认才开始 Railway 实施，D3 暂缓。包级依赖与验收如下。

## 目标与交付

提供与平台无关的只读健康上下文接入，OpenClaw 保留为一个适配端。交付独立 post-P6 接入契约、自研 Skill、Markdown 输出规范、业务 Webhook 发送链路和两个接入端的测试。

## 顺序

1. 先明确 context 范围/版本/生成时间/数据质量、JSON 与 Markdown 对应关系、凭据撤销和每次查询审计。Markdown 通过鉴权接口获取，不公开整个 Inbox。若需对外查询，仅在合同批准后给公共应用增加明确只读路由/独立凭据并复验两入口矩阵；内部 report/ack/admin 不随之开放。
2. 识别并拆出 OpenClaw 路径、固定 consumer 和 agent_id 的绑定；不直接改名破坏现有接口。确定兼容或迁移方式及其测试。
3. 将“通知被接收”与“业务分析完成”区分，保留旧 OpenClaw ack 的兼容语义。如果确需同时独立投递给多个系统，先定义每个接入方的投递状态，再改 schema；不能用多个 consumer 名复用同一全局 consumed 位。
4. 实现 allowlisted 轻事件、明确接收地址、签名/防重放、幂等与有界重试；不把 arbitrary URL、raw samples、密钥或健康值放进通知。Railway 平台 webhook 不是健康事件发送器。
5. 用 OpenClaw 兼容客户端和一个普通非 OpenClaw 接收器证明共用契约。Skill/Markdown 使用合成示例，不携带用户数据或凭据；平台运行权限另行验证。

## 验收与范围

- [ ] 两个接入端读取一致的授权聚合视图；未授权/过期凭据和数据范围越界被拒绝。
- [ ] 业务 Webhook 实际发送、失败重试和重复通知有测试，不能只交付 receiver。
- [ ] OpenClaw 现有模板报告/ack 与输出控制回归通过；通用 Skill 文本不冒充执行权限隔离。
- [ ] 不默认增加外部报告回写、任意工具调用、Event Bus、多用户或云模型。

完成后汇报；下一个包由用户选择。通用接入不是首轮 Railway 核心部署的前置。
