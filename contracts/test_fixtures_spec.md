# test_fixtures_spec.md

## Fixture 目标

测试不追求医学正确性，优先验证：

```text
链路可靠
数据幂等
删除 / 更新可处理
summary 可重建
OpenClaw 只能看到聚合 context
输出边界不越界
```

## 必备 fixture

```text
ingest_batch_sample.json
openclaw_event_sample.json
context_sample.json
```

## Golden tests

```text
同一 fixture 重放两次，health_samples 数量不增加
删除事件后 summary 可重建
跨时区样本 local_date 正确
睡眠补全后 daily summary 更新
OpenClaw context 不含 external_uuid 列表或 raw sample dump
context_sample 的 personal_baselines 仅含三个 Today Brief 指标且排除 latest day
Today Brief snapshot 不含诊断 / 用药 / 紧急判断
个人 baseline 样本不足时 snapshot 使用固定非诊断低置信度文案
```
