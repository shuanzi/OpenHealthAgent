# P6. 端到端硬化与发布门槛

## 目标

把 iOS、health-server、OpenClaw 串成可用于 Internal Alpha / Private Beta 的本地 MVP，并完成发布红线检查。

## 可改范围

允许修改：

```text
部署脚本
Docker Compose / 本地服务配置
诊断面板文案
安装说明
测试命令
```

不得修改：

```text
发布红线
隐私默认值
OpenClaw 只读
MVP 禁用能力
不进入商业化 / 不做公开 App Store 发布承诺
```

## 任务

1. 编写本地安装说明：health-server、OpenClaw package、iOS 配置。
2. 编写 Docker Compose 或本地启动脚本。
3. 实现本地诊断面板或诊断 CLI。
4. 跑通 E2E happy path。
5. 跑通 failure path：server 离线、OpenClaw 离线、重复 batch、删除样本、部分授权。
6. 完成隐私 / 安全 / App Review 材料草案。
7. 完成删除本地数据路径说明。
8. 完成 release gate checklist。

## 验收条件

```text
真实或模拟 iOS 数据可上传到 health-server
summary 可生成
OpenClaw 可拉 context 并生成 Today Brief
事件可 ack
诊断面板可看到同步、outbox、summary、OpenClaw 状态
健康 payload 不进入外部 telemetry
高风险能力被拒绝
删除本地数据路径明确
公开发布红线未满足前不标记 public release
```

## 测试方式

```text
E2E happy path
E2E OpenClaw offline recovery
E2E duplicate / delete / partial auth
security regression
privacy checklist
release gate checklist
manual real-device smoke test
```

## 阶段完成输出

```text
Internal Alpha build notes
Private Beta readiness notes
E2E test report
release gate checklist
P6 acceptance checklist
```
