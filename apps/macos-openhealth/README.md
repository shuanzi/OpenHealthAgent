# OpenHealthMac（macOS 原生家庭与桌面工作台）

`OpenHealthMac` 是面向 macOS 14+ 的原生 SwiftUI 只读健康浏览与家庭管控工作台（Swift 6.0），覆盖 [ADR 0008](../../docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md) 的 PD-S2A 只读能力与 [ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 的家庭管理、个人 Agent 归档浏览能力。当前已完成本地包单测，实际签名 `.app` 与真机系统 Keychain 集成属于独立现场验收（见 [STATUS](../../docs/STATUS.md)）。

## 构建与运行

使用脚本在仓库外构建并打包为 `.app`（默认使用 ad-hoc 签名，不包含 `keychain-access-groups` entitlement，无需 Apple Account）：

```bash
bash apps/macos-openhealth/scripts/build_app_bundle.sh
open /tmp/openhealth-mac-app/OpenHealthMac.app
```

脚本支持通过环境变量调整输出与配置：`OHA_MAC_SCRATCH_PATH`（默认 `/tmp/openhealth-mac-build`）、`OHA_MAC_OUTPUT_DIR`（默认 `/tmp/openhealth-mac-app`）、`OHA_MAC_CONFIGURATION`（默认 `release`）。

如需使用合成夹具本地预览只读界面，可运行 `apps/macos-openhealth/scripts/serve_synthetic_fixture.py` 并通过 `OHA_DESKTOP_CONFIG` 指向其生成的临时配置文件。

## 双凭据与环境变量

工作台仅连接本机 `http://127.0.0.1:<port>` 回环服务（禁用重定向与缓存），通过两份独立 `0600` JSON 配置文件加载 Bearer 凭据：

| 凭据用途 | 环境变量覆写 | 默认路径 | 协议标识 | 边界说明 |
| --- | --- | --- | --- | --- |
| 只读桌面查询 | `OHA_DESKTOP_CONFIG` | `~/OpenHealthAgentPersonal/setup/desktop-read.json` | `oha-desktop-read-v2` | 访问 `/local/v2/*` 只读端点与成员列表；由 `mac_admin desktop-token` 签发 |
| 本机家庭管理 | `OHA_DESKTOP_ADMIN_CONFIG` | `~/OpenHealthAgentPersonal/setup/desktop-admin.json` | `oha-desktop-admin-v1` | 仅家庭配置启用，须与只读配置同 origin；由 `mac_admin desktop-admin-token` 签发；缺失时仍可只读浏览但写管控禁用 |

签发、轮换与吊销命令见[家庭配置与 Agent 运行手册](../../docs/deployment/family_warehouse_and_agent_runbook.md#2-签发轮换与吊销桌面凭据desktop-readjson-与-desktop-adminjson)。

## 功能概览

- **八大工作区视图（`⌘1`–`⌘8`、`⌘R` 刷新）与菜单栏状态入口**：`概览`、`每日汇总`、`全部指标`、`睡眠分期`、`体能训练`、`同步与审计`、`简报与记录`、`家庭与管控`。
- **单成员隔离切换**：顶栏成员选择器自动排除待删除成员，切换成员时重置本地快照、分页游标与筛选条件，所有 `/local/v2/*` 请求严格绑定所选 `member_id`。
- **简报与记录（`AgentRecordsView`）**：以 `daily_brief` / `monitoring_record` 过滤并分页浏览外部 Personal Agent 写回的本地归档；Markdown 正文按不受信任内容以纯文本只读呈现，不执行脚本或加载远程资源。
- **家庭与管控（`FamilyControlView`）**：新增/重命名/确认删除非主成员；生成 `oha-family-pair-v1` 邀请二维码、核对 6 位配对短码并提交 Relay 登记、撤销/重试及沿用原 `device_id` 重配；签发/撤销成员专属 Agent Token 并复制 MCP / CLI 配置；管理本地防抖出站 Webhook。

## 单元测试

```bash
swift test --package-path apps/macos-openhealth
```

相关契约：[本机桌面只读协议](../../contracts/local_desktop_read_v2.md)、[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)。
