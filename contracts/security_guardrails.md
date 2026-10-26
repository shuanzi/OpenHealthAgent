# security_guardrails.md

## 默认安全姿态

```text
local-first
默认不联网
默认不云同步
默认不外发健康上下文
默认不上传 telemetry 或健康 payload
默认 OpenClaw 只读
```

## iOS → health-server

```text
已注册 device_id
HMAC 签名覆盖 method、完整 request target（path + raw query string）、timestamp、body hash
timestamp 防重放
LAN / Tailscale 优先
HTTPS 或受控本地网络
Outbox 重试
```

## health-server → OpenClaw

```text
只传轻事件
不传 raw samples
OpenClaw 按范围拉取 context
context 只包含聚合数据
webhook 只走 127.0.0.1 / Docker 内网 / 本地可信网络
```

## 禁用能力

```text
health.raw.export
health.raw.sample_dump
health.write
health.delete
health.share
health.notify_contact
health.medical_diagnosis
third_party_health_skill
external_telemetry_payload
cloud_mode_default_on
```

## 日志规则

```text
错误日志不保存原始健康 payload
审计日志保存必要元数据和 scope，不保存大段 raw sample
报告文件避免过多敏感医学细节
crash log 必须剥离健康数据
```

## Codex 必须添加的测试

```text
invalid HMAC
replay timestamp
unknown device
forbidden tool call
raw export rejected
logs do not include payload snippets
context does not include raw sample dump
```
