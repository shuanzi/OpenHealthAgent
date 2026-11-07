# RW3 私网接入协议（合成验证）

用户选择先在私网验证普通 HTTP 接收器。协议适用于同一受控网络的单接收端，首轮只处理合成样本。在本地隔离网络验证本合同。公网 8080 的路由清单以 [RW2 合同](post_p6_railway_synthetic.md)为准；OpenClaw 继续使用自己的 token、报告和 ack 协议。

## 读取七天摘要

在显式启用读取凭据的 test 服务中，私网 8787 提供 `GET /api/v1/integrations/summary`。服务端保存接收器专属 Bearer token 的 SHA-256 摘要和 Unix 秒级到期时间。停用或轮换凭据后重启服务，旧凭据失效。过期、缺失或错误的凭据返回 401；显式要求额外查询参数返回 403。公共 8080 对同一路径返回 404。

`Accept: application/json`（默认）或 `text/markdown` 选择表达方式，成功返回 200 和 `Cache-Control: no-store`。其他媒体类型返回 406。两种表达共享 `context_id`、`summary_version`、`generated_at`、`period`、`data_quality` 和 `daily_metrics` 的内容；两次请求的生成时间分别记录。日期以最近有观测的日期为终点，与旧 OpenClaw 聚合查询一致。相同聚合状态返回相同的上下文标识；接收方须展示缺失天数。每次查询把授权结果写入审计，调用方无权访问原始记录、整个 Inbox、报告写入或事件 ack。

## 发送与接收通知

发送目标由适配器配置，合成验证只向私网接收器的 `POST /hooks/health` 发送。允许的 JSON 字段如下。

```json
{
  "event_id": "00000000-0000-4000-8000-000000000001",
  "type": "health.daily.updated",
  "affected_dates": ["2026-01-01"],
  "context_ref": "summary/7d"
}
```

`event_id` 是稳定的事件 UUID。`affected_dates` 为最多 90 个 ISO 日期的数组。`context_ref` 指向当前授权摘要；发送方不指定查询 URL，协议不承诺重现历史快照。接收器拒绝额外字段、未知类型、raw 样本和数值，消息体上限为 8 KiB。

每次发送生成新的 UUID nonce。发送方用独立的 Webhook 密钥对以下字节序列计算 HMAC-SHA256，十六进制小写签名放在 `X-RW3-Signature`。时间戳和 nonce 分别放在 `X-RW3-Timestamp`、`X-RW3-Nonce`。下列各行用单个 LF 分隔；最后一个 LF 后拼接收到的原始正文字节。

```text
v1
POST
/hooks/health
<Unix 秒>
<nonce>
<原始 JSON 正文>
```

接收器校验签名和正负 300 秒时间窗。首次持久记录后返回 202，完全相同的签名重放返回 409。同事件用新 nonce 和签名重试，内容相同返回 200，内容冲突返回 409。常驻发送器每次领取只发送一次，遇到重定向即停止。成功的 2xx 只确认通知送达。接收器用另一把只读凭据拉取 Markdown；OpenClaw 独立完成自己的报告与 ack。

## 持久投递与恢复

启用私网投递后，server 对已有 v2 仓库应用[附加表](schema_rw3_private_delivery.sql)。每个新建的日更新事件与其接收端投递记录在同一入库事务中提交，主键为接收端和事件 ID。启用前的历史事件不自动补发。停用期间保留原有记录，重新启用时可以续投；重复上传同一批次不会新增投递。OpenClaw 的报告和 ack 继续使用原 Outbox 状态。

独立发送器在私网 8787 以专属 Bearer 凭据调用 `POST /api/v1/integrations/deliveries/claim`。服务器按该凭据绑定固定接收端，返回白名单事件、一次性租约 ID，或在无工作时返回 204。发送器向已登记接收器投递后，以 `POST /api/v1/integrations/deliveries/{event_id}/result` 和 `X-Delivery-Lease`、`X-Delivery-Result` 两个头提交本次结果。公共 8080 不开放这两个操作。发送器无健康卷、摘要读取凭据或 OpenClaw token。

每次领取持久增加一次尝试，租约有效 10 秒。2xx 标记已送达；连接错误、408、429 或 5xx 在 5、10 秒后重试，最多领取 3 次。其他 HTTP 错误及不合规事件直接标为失败。影响日期超过 90 天的通知在发送前记录为失败，原始上传及 OpenClaw 流程仍可完成。发送进程在网络请求前后均可中断；租约过期后，下一次领取会使用新租约和新签名重投，旧租约的结果返回 409。最后一次租约过期且没有结果时记录失败原因 `lease_expired`，此时实际送达情况未知。接收端依靠持久事件 ID 去重，终态失败保留供检查。

## 验证边界

运行 `make rw3-private-check` 使用一次性 Docker 内部网络和独立容器验证断线、重复通知和恢复。验收驱动提交签名合成批次，并通过只读查询核对两个系统的状态。详见 [RW3 工作包](/mvp_task_package/post_p6/railway/RW3_generic_integration.md)及[本地验证记录](/docs/evidence/rw3_private_protocol.md)。
