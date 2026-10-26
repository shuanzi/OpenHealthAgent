# P1. health-server 核心与本地仓库

## 目标

实现 Mac / 本地主机上的 health-server 基础能力：服务启动、配置、本地数据库、迁移、设备认证、审计、诊断接口。

## 可改范围

允许修改：

```text
health-server 内部模块划分
ORM / migration 工具
配置文件格式
日志库
```

不得修改：

```text
本地优先
SQLite / SQLCipher 主路线
默认不上传 telemetry 或健康 payload
审计日志必做
OpenClaw 不直接读 DB
```

## 任务

1. 实现 `GET /healthz`。
2. 实现 `GET /api/v1/admin/diagnostics`，返回本地服务状态，不返回原始健康 payload。
3. 实现 DB 初始化与迁移。
4. 实现 SQLCipher 支持或加密存储抽象：生产模式不得默认明文，dev/test 模式需显式开关。
5. 实现 device registry、HMAC / timestamp 防重放校验模块。
6. 实现 audit_log repository。
7. 实现配置项：DB path、encryption mode、allowed devices、OpenClaw webhook URL、log level。

## 验收条件

```text
服务可本地启动
数据库可初始化
迁移可重复执行
HMAC 签名校验通过 / 拒绝用例正确
诊断接口可显示 schema version、DB 状态、outbox backlog、最近任务状态
日志不打印原始健康 payload
```

## 测试方式

```text
unit: config / HMAC / timestamp
integration: migration / DB init / audit write
contract: healthz / diagnostics
security: invalid signature / replay / unknown device
log redaction test
```

## 阶段完成输出

```text
health-server skeleton
migration files
admin diagnostics API
安全配置文档
P1 acceptance checklist
```
