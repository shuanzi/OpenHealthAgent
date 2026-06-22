# P2. ingest API 与 event_outbox

## 目标

实现 iOS → health-server 的数据上传闭环，以及 server → OpenClaw 的轻事件 outbox。

## 可改范围

允许修改：

```text
入库 repository 细节
错误码细节
outbox 重试策略
batch size 建议
```

不得修改：

```text
批量上传接口语义
OpenClaw 不接收 raw samples
日志不保存原始健康 payload
幂等、去重、tombstone 必做
```

## 任务

1. 实现 `POST /api/v1/mobile/ingest-batch`。
2. 实现 `GET /api/v1/mobile/sync-status`。
3. 支持 samples、workouts、sleep_segments 三类 MVP payload。
4. 实现 batch id 幂等。
5. 实现 external_uuid / source / time range 去重。
6. 实现 upsert 和 delete tombstone。
7. 实现单位标准化和时区标准化。
8. 根据 affected_dates 写入 `event_outbox` 轻事件。
9. 实现 outbox retry 状态，不要求本阶段真正调用 OpenClaw。

## 验收条件

```text
重复提交同一 batch 不重复入库
重复 sample 正确 upsert
delete 操作不物理丢失审计轨迹，形成 tombstone
affected_dates 计算正确
event_outbox 生成 health.raw.ingested / health.daily.updated 类轻事件
返回 202 / accepted 语义
异常不会泄露健康 payload 到日志
```

## 测试方式

```text
contract: ingest-batch / sync-status
fixture replay: ingest_batch_sample.json
unit: normalize units / timezone
integration: idempotency / dedup / tombstone / event_outbox
security: invalid HMAC / replay / unknown device
log redaction test
```

## 阶段完成输出

```text
ingest API
sync status API
event_outbox persistence
数据质量测试
P2 acceptance checklist
```
