# OpenHealthMac（macOS 原生家庭与桌面工作台）

`OpenHealthMac` 是面向 macOS 14+ 的原生 SwiftUI 只读健康浏览与家庭管控工作台（Swift 6.0），覆盖 [ADR 0008](../../docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md) 的 PD-S2A 只读能力与 [ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 的家庭管理、个人 Agent 归档浏览能力。PD-S2A 与 FM1 已于 2026-12-04 完成 release `.app` 与签名 `MacKeychainBridge` 系统钥匙串现场验收；新增 PR #60/#62 能力及持续稳定性观察见 [STATUS](../../docs/STATUS.md)。

## 构建与运行

使用脚本在仓库外构建并打包为 `.app`（默认使用 ad-hoc 签名，不包含 `keychain-access-groups` entitlement，无需 Apple Account）：

```bash
bash apps/macos-openhealth/scripts/build_app_bundle.sh
open /tmp/openhealth-mac-app/OpenHealthMac.app
```

脚本支持通过环境变量调整输出与配置：`OHA_MAC_SCRATCH_PATH`（默认 `/tmp/openhealth-mac-build`）、`OHA_MAC_OUTPUT_DIR`（默认 `/tmp/openhealth-mac-app`）、`OHA_MAC_CONFIGURATION`（默认 `release`）。

构建时还可设置以下变量，供从 Finder 启动的 App 自动发现运行依赖。运行时同名变量的优先级高于打包默认值，高级设置中的手动选择优先。

| 构建或运行变量 | Info.plist 键 | 指向 |
| --- | --- | --- |
| `OHA_PYTHON_EXECUTABLE` | `OHADefaultPythonExecutable` | 可导入 `sqlcipher3`、`cryptography`、`pyhpke` 的 Python 解释器 |
| `OHA_SERVER_PYTHONPATH` | `OHADefaultServerPythonPath` | 包含 `health_server/mac_admin.py` 的服务端源码目录 |
| `OHA_KEYCHAIN_HELPER` | `OHAKeychainHelperPath` | 已签名的 `OpenHealthOwner.app` 或其中的 `MacKeychainBridge` |

如需使用合成夹具本地预览只读界面，可运行 `apps/macos-openhealth/scripts/serve_synthetic_fixture.py` 并通过 `OHA_DESKTOP_CONFIG` 指向其生成的临时配置文件。

## 首次启动与配对

1. 缺少桌面只读凭据时，App 显示欢迎向导。新建模式填写机主称呼与 HTTPS 中转地址，升级模式选择已有个人配置 `mac_owner.json` 或 `mac-owner.json`，并可提供旧 Relay 配置。向导启动本机 LaunchAgent 并签发两份桌面凭据。Python、服务端源码和签名密钥桥都可在「高级设置」选择，受保护的 FileKeys 仅通过显式开启测试/开发模式使用。
2. 向导就绪后复制 `OHA_RELAY_CONFIG` 到云端中转环境，再点击验证，查看网络、签名和单次扫码信箱状态。升级未提供旧 Relay 配置时，复制生成的公钥绑定并合并到云端配置。复制的完整云端配置含中转凭据。
3. 在「概览」或空库页面，开箱清单会显示中转、首台手机、首笔入库和常驻 Personal Agent 进度。当前成员有活跃手机但尚未入库时，工作台在前台每 3 秒检测一次，最长 5 分钟，看到首笔数据即停止。清单支持一键签发日常简报或只读健康问答凭证，并复制 Token、MCP 模板或 CLI 环境变量。
4. 在「家庭与管控 → 连接 iPhone」生成连接二维码。默认提供同步及近 60 天活动、身体、心率与睡眠四组本人分析，简报默认关闭。手机可接受、收窄或选择仅同步，Mac 会显示手机实际同意的范围。手机在线扫描一次后自动回传，双方只核对一次完整回码的 6 位数字，机主确认绑定。网络受限时可通过 Mac 摄像头回扫或可信本机粘贴导入同一完整回码，再核对短码。

本人分析开通需要新版 Owner 本机服务，服务不支持时会明确提示升级，不会静默改成仅同步。一次扫码还需在线配对信箱；信箱创建失败时会明示离线引导，并保留本人分析范围，通过可信本机导入完整回码继续。可关闭分析选项生成兼容旧版的仅同步邀请。同设备重新配对使用同一组选项；已有活跃设备继续通过旁边的「每日健康」独立开通、收窄或撤销，无需重配。

简报须两端明确同意、全部五组（含生活记录）可见且不隐藏评分。Mac 确认绑定只表示配对提交或激活，分析开通由本机服务单独恢复和重试；开通进度见「每日健康」，失败不影响同步。邀请及回码含配对凭据，请勿截图、转发或写入日志。

向导使用固定文件名 `desktop-read.json` 和 `desktop-admin.json`。如通过环境变量移动初始化目录，请让两份文件位于同一个设置目录。已签发凭据可独立覆写路径。


## 双凭据与环境变量

工作台仅连接本机 `http://127.0.0.1:<port>` 回环服务（禁用重定向与缓存），通过两份独立 `0600` JSON 配置文件加载 Bearer 凭据：

| 凭据用途 | 环境变量覆写 | 默认路径 | 协议标识 | 边界说明 |
| --- | --- | --- | --- | --- |
| 只读桌面查询 | `OHA_DESKTOP_CONFIG` | `~/OpenHealthAgentPersonal/setup/desktop-read.json` | `oha-desktop-read-v2` | 访问 `/local/v2/*` 只读端点与成员列表；由 `mac_admin desktop-token` 签发 |
| 本机家庭管理 | `OHA_DESKTOP_ADMIN_CONFIG` | `~/OpenHealthAgentPersonal/setup/desktop-admin.json` | `oha-desktop-admin-v1` | 仅家庭配置启用，须与只读配置同 origin；由 `mac_admin desktop-admin-token` 签发；缺失时仍可只读浏览但写管控禁用 |

签发、轮换与吊销命令见[家庭配置与 Agent 运行手册](../../docs/deployment/family_warehouse_and_agent_runbook.md#2-签发轮换与吊销桌面凭据desktop-readjson-与-desktop-adminjson)。

## 功能概览

- **九项工作台导航**依次对应 `⌘1`–`⌘9`。概览、长寿与实验、每日趋势、指标探索、睡眠分期、体能训练、Agent 协作、同步与审计、家庭与管控。`⌘R` 刷新当前页。
- **单成员隔离切换**：顶栏成员选择器自动排除待删除成员，切换成员时重置本地快照、分页游标与筛选条件，所有 `/local/v2/*` 请求严格绑定所选 `member_id`。
- **分页与刷新**：每日、样本、训练、同步流水、审计和归档采用 6 类服务端 keyset 分页（训练默认 20 条/页、归档 30 条/页）；睡眠、实验、日志、记忆与家庭资源采用有界本地分页。刷新由单一可取消任务拥有，区分 full/section/page/metricSelection/agentSchedule 五种粒度，切页或调度刷新仅拉所需资源。
- **Agent 协作（`⌘7`）**：归档记录与个人 Markdown 记忆双子页签，支持晨间、晚间、周复盘和监测筛选；管理授权后可处理记忆提议与过期整理。`AgentDailyScheduleCard` 提供每日/周一合并定时协作配置、只读预览、真实试运行与七态记录（`queued`、`delivered`、`archived`、`failed`、`expired`、`missed_window`、`cancelled`）；`delivered` 仅表示 HTTP 2xx 受理，`archived` 才表示已归档。
- **归档正文与周复盘**：`SafeAgentMarkdownView` 使用封闭单行白名单安全排版（标题、加粗、列表、`SwiftUI.Grid` 表格），零可点击外链、远图、HTML/WebView；完整原文切换与不支持内容的字面降级均保留 Hide Scores 占位保护。`WeeklyReviewTrendCard` 为周复盘附 12 周基线趋势小多图（默认 4 项 + 有效时可选夜间 HRV），客观零值与缺测分开显示。
- **家庭与管控（`⌘9`，`FamilyControlView`）**：新增/重命名/确认删除非主成员；连接 iPhone 时一次扫码合并同步与本人分析授权、核对完整签名回码的 6 位短码，保留旧版仅同步、撤销/重试及沿用原 `device_id` 重配；签发/撤销成员专属 Agent Token 并复制 MCP / CLI 配置；管理 8 类 Webhook 原子事件（3 入库 + 5 定时 `*_due`）、`rotate_secret` 轮换与一次性 `whsec_` Standard Webhooks 密钥展示弹窗。

## 构建与测试

```bash
swift build --package-path apps/macos-openhealth
OPENHEALTH_PYTHON=/path/to/health-server-venv/bin/python swift test --package-path apps/macos-openhealth
```

真实后端测试使用 `OPENHEALTH_PYTHON` 指定的解释器，或从 `PATH` 查找 `python3.12`。该环境需安装 health-server 测试依赖。测试在临时目录中创建合成 SQLCipher 仓库，并通过回环接口请求真实路由。找不到解释器时会跳过这组后端用例。

相关契约：[本机桌面只读协议](../../contracts/local_desktop_read_v2.md)、[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)、[洞察、长寿与 Markdown 记忆契约](../../contracts/insights_longevity_and_memory_v1.md)、[Agent 每日与周复盘定时协作契约](../../contracts/agent_daily_schedule_v1.md)、[本机 Markdown 记忆规范](../../docs/markdown_memory_spec_v1.md)。
