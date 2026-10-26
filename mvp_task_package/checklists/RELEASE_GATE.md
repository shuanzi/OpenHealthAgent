# RELEASE_GATE.md

## 不满足以下条件，不得标记为公开发布

```text
HealthKit 权限文案已确认
本地删除路径已确认
OpenClaw tool allowlist 已确认
cloud mode 不在 MVP 内或默认关闭
健康数据不进入外部 telemetry
insight 不做诊断、用药或紧急判断
raw data 不被推给 OpenClaw
日志与报告不泄露过多敏感数据
备份 / 恢复未被误标为已支持
Event Bus / 多用户 / 云端 SaaS 未被误纳入 MVP
```

## Limited MVP 允许状态

```text
单用户
单 iPhone
单 Mac / 本地主机
LAN / Tailscale
本地 health-server
OpenClaw health package allowlist
本地诊断面板
本地删除路径
隐私政策和 App Review 材料草案
```

## 发布输出

```text
安装说明
卸载说明
删除本地数据说明
隐私说明草案
测试报告
已知限制
```
