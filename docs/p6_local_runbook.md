# P6 本地运行与数据删除手册

本手册仅用于 **Internal Alpha dev/plaintext 技术预览**。它不是 Private Beta、production ready 或公开发布说明。

## 安装与启动

需要 Python 3.12、Node.js 20+、Xcode（仅构建 iOS App）以及本地 OpenClaw。先安装仓库已有开发依赖：

```bash
python3 -m pip install -r requirements-dev.txt
cp .env.example .env.p6.local
```

在未提交的 `.env.p6.local` 中替换 device ID、device secret 与独立的 OpenClaw token。不得使用示例 secret。默认监听 `127.0.0.1`，数据库固定为显式 `dev/plaintext`；server 自身仍拒绝 production 明文存储。

```bash
./scripts/run_p6_local.sh
```

脚本启动实际 `health-server` 与 `packages/openclaw-health` pull worker。OpenClaw 隔离 profile、agent、plugin allowlist 与本地 Ollama 配置继续以 [`../packages/openclaw-health/README.md`](../packages/openclaw-health/README.md) 为准。

真实 iPhone 不能访问 Mac loopback。仅在受信任 LAN 人工复核时，显式把 `HEALTH_SERVER_BIND_HOST` 改为 Mac 的 LAN 地址或 `0.0.0.0`；`HEALTH_SERVER_BASE_URL` 仍保持 worker 使用的 loopback URL。在 App 配对页填写 iPhone 可达的 Mac LAN URL、同一 device ID 与 secret。不要向公网开放端口。

## iOS 配置

1. 用 Xcode 打开 `apps/ios-healthbridge/HealthBridge.xcodeproj`，选择本地签名 Team 和 iOS 17+ 真机。
2. 在 App 中只选择四组 MVP 核心读取权限；确认系统没有 HealthKit 写入请求。
3. 输入上一步预注册的本地 server URL、device ID 和 secret，完成配对后手动同步。
4. 仓库验收报告必须只保存状态、计数和时间，不抄录健康值、地址、设备标识或 secret。2026-07-14 已完成既有已安装 HealthBridge 的真机链路 smoke，但当前 P6 commit 因本机缺少 Development Team/签名 identity 未重新签名安装，不能替代 current signed build gate。

使用 iPhone Mirroring 或其他自动化输入配对信息时，每次输入前都要人工复核焦点，尤其不得在无法确认 SecureField 聚焦时注入 secret。若凭据误入明文字段或截图，应立即轮换使旧凭据失效，并仅记录脱敏处置结果。

## 只读诊断

```bash
python3 scripts/p6_diagnostics.py --db ./var/p6/health.db
python3 scripts/p6_diagnostics.py --db ./var/p6/health.db --json
```

CLI 用 SQLite read-only 模式显示：iOS 最近成功同步、仓库/schema、持久化成功/失败 batch 计数、事件 backlog、最近 summary、OpenClaw 最近活动、最近 insight 与阻断审计。失败计数只包含已持久化 batch，**不代表所有被拒 HTTP**；OpenClaw `observed` 只表示观察到活动，**不代表持续连接**。输出不含健康值、raw record、device ID、请求体或 secret。未认证的 HTTP diagnostics endpoint 没有因此扩权。

## 停止、卸载与删除本地数据

先 `Ctrl-C` 停止本地脚本。删除不可恢复，MVP 不提供备份/恢复；操作前先用上面的只读 CLI 保存仅含状态/计数/时间的确认记录，并核对目标路径：

```bash
find ./var/p6 -maxdepth 3 -type f -print
```

默认 server 数据路径如下：

```text
./var/p6/health.db
./var/p6/health.db-wal
./var/p6/health.db-shm
./var/p6/inbox/
```

确认进程已停止且路径正确后，删除数据库、WAL/SHM 与派生 Inbox。`audit_log` 位于同一个数据库中，也会同时删除；不要把删除后的审计状态误称为仍可追溯。

```bash
rm -f ./var/p6/health.db ./var/p6/health.db-wal ./var/p6/health.db-shm
rm -rf ./var/p6/inbox
rm -f ./.env.p6.local
```

随后从 health-server 的未提交配置移除/轮换该 device secret 和 OpenClaw token。从 iPhone 删除 App 会移除 App container 中的 Outbox/anchor/state；iOS Keychain 项可能在卸载后保留，而当前 MVP 没有一键清除 Keychain 的用户界面。需要强删除保证时应停止使用并轮换 server secret；这一 UX 缺口是 Private Beta / public release blocker。SSD/文件系统删除也不等同于可证明的物理安全擦除。
