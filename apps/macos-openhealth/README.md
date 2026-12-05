# OpenHealthMac（macOS 原生家庭与桌面工作台）

`OpenHealthMac` 是面向 macOS 14+ 的原生 SwiftUI 只读健康浏览与家庭管控工作台（Swift 6.0），覆盖 [ADR 0008](../../docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md) 的 PD-S2A 只读能力与 [ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 的家庭管理、个人 Agent 归档浏览能力。当前已完成本地包单测，实际签名 `.app` 与真机系统 Keychain 集成属于独立现场验收（见 [STATUS](../../docs/STATUS.md)）。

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
4. 在「家庭与管控」生成邀请并用 HealthBridge 扫描。支持在线信箱时，Mac 收到回码便显示同样的 6 位数字，机主核对后点击确认绑定。离线时可在 Mac 授权使用摄像头回扫手机回码，或粘贴回码并输入手机显示的短码。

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
- **Agent 协作**支持晨间、晚间、周复盘和监测筛选。简报与个人 Markdown 记忆以纯文本呈现。获得本机管理授权后，可采纳或归档记忆提议、整理过期条目。
- **家庭与管控（`FamilyControlView`）**：新增/重命名/确认删除非主成员；生成在线或离线邀请二维码、核对 6 位配对短码并提交 Relay 登记、撤销/重试及沿用原 `device_id` 重配；签发/撤销成员专属 Agent Token 并复制 MCP / CLI 配置；管理本地防抖出站 Webhook。

## 构建与测试

```bash
swift build --package-path apps/macos-openhealth
OPENHEALTH_PYTHON=/path/to/health-server-venv/bin/python swift test --package-path apps/macos-openhealth
```

真实后端测试使用 `OPENHEALTH_PYTHON` 指定的解释器，或从 `PATH` 查找 `python3.12`。该环境需安装 health-server 测试依赖。测试在临时目录中创建合成 SQLCipher 仓库，并通过回环接口请求真实路由。找不到解释器时会跳过这组后端用例。

相关契约：[本机桌面只读协议](../../contracts/local_desktop_read_v2.md)、[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)、[洞察、长寿与 Markdown 记忆契约](../../contracts/insights_longevity_and_memory_v1.md)。
