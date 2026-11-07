# RW3：通用 API、Skill、Markdown 与 Webhook

本包承接 RW2 已验收的双入口 server 和独立 worker。首个普通 HTTP 接收器按用户确认走私网，公网沿用 RW2 边界。执行状态见 [STATUS](../../../docs/STATUS.md)。

## 目标与交付

提供与平台无关的只读健康上下文接入，OpenClaw 保留为一个适配端。交付独立 post-P6 接入契约、自研 Skill、Markdown 输出规范、业务 Webhook 发送链路和两个接入端的测试。

## 首个接入端与边界

首个接收器与 server 同处私网。接收器验证轻事件并记入自己的收件库，再用专属只读凭据从 8787 读取授权摘要。客户端可以选择 JSON 或 Markdown。云上设备入口 8080 的路由清单继续适用；外网系统直接拉取摘要需要另行确定暴露范围与验收条件。

[私网协议](../../../contracts/post_p6_private_integration.md)定义字段、鉴权、幂等和响应；[本地验收记录](../../../docs/evidence/rw3_private_protocol.md)列出当前覆盖范围。常驻发送器通过私网领取持久队列中的任务；中断窗口和失败处置见[持久投递验收](../../../docs/evidence/rw3_persistent_delivery.md)。

## 实施顺序与验收

1. **先确定可读取的内容。** 独立的 post-P6 接入合同限定首个合成接收器只读 7 天的 `summary`，复用 [聚合构建器](../../../services/health-server/health_server/summary.py)。JSON 与 Markdown 对同一份聚合结果给出相同的 `context_id`、`summary_version`、生成时间、日期范围和数据质量。数据更新后再查询可能得到新版本，客户端按实际返回的版本引用。每个接入端单独授权、可过期和撤销，每次查询结果进入审计；只读响应从鉴权接口返回。
2. **用两个客户端核对同一视图。** [现有路由](../../../services/health-server/health_server/app.py)把 OpenClaw 查询、报告与 ack 放在私网；[现有实现](../../../services/health-server/health_server/openclaw.py)校验固定 consumer，匹配报告存在后才允许业务 ack。保留此流程，用固定合成输入比较旧客户端和普通客户端的日期、质量、版本和允许的聚合值。普通接收器只取得自己的读取凭据，另测拒绝读取原始记录、写报告和确认 OpenClaw 事件。
3. **验证真实发送与重试。** 首个接收器只接收 `health.daily.updated`，按白名单构造事件 ID、类型、影响日期及逻辑上下文引用。接收器从自己的配置解析查询地址；通知中不传健康值、token 或任意 URL。发送目的地须预登记，使用单独的签名密钥、时间戳和防重放校验。测试接收器持久记录事件后返回 2xx；模拟响应丢失，用新签名重投同一事件，接收器只处理一次。验证暂时故障有界重试、超限后可查失败原因。现有 [Webhook 处理函数](../../../packages/openclaw-health/lib/webhook.mjs)可供兼容回归，验收还需要捕获发送端发出的真实 HTTP 请求。
4. **分别记下送达和报告完成。** 普通接收器的 2xx 只确认通知送达，OpenClaw 的 ack 继续确认对应报告已存在。[现有 Outbox](../../../contracts/schema_contract_v1.sql)的状态按事件共享。如果两者同时处理同一事件，先确定按事件和接收端保存送达结果的持久化与迁移方案，再实现发送器。分别让一端停机、另一端先成功，验证重启后各自续跑，互不吞掉通知或重复写报告。
5. **交付可直接使用的 Skill 与 Markdown 示例。** 自研通用 Skill 说明如何从配置取目标、验证返回范围、引用日期与质量、拒绝高风险输出。Markdown 示例覆盖完整与缺失数据；接入方凭据及可调用工具由适配器约束。以普通接收器完成一次“收到通知 → 拉取授权摘要 → 呈现 Markdown”的合成测试，再回归原 OpenClaw 报告、ack 和输出门禁。

## 验收与范围

- [x] 两个接入端读取一致的授权聚合视图；未授权/过期凭据和数据范围越界被拒绝。
- [x] 业务 Webhook 实际发送、失败重试和重复通知有测试，不能只交付 receiver。
- [x] OpenClaw 现有模板报告/ack 与输出控制回归通过；通用 Skill 文本不冒充执行权限隔离。
- [x] 不默认增加外部报告回写、任意工具调用、Event Bus、多用户或云模型。

完成后汇报；下一个包由用户选择。通用接入不是首轮 Railway 核心部署的前置。
