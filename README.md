<p align="center">
  <img src="apps/brand/still-chamber/openhealth-mac.svg" width="96" alt="OpenHealth Mac">
</p>

<h1 align="center">OpenHealthAgent</h1>

<p align="center">
  在自己的 Mac 上查看 Apple 健康趋势，按需授权 AI 助手做周复盘。
</p>

<p align="center">
  <strong>简体中文</strong> · <a href="README.en.md">English</a>
</p>

[体验示例](#在-mac-上体验示例) · [接入自己的数据](#接入自己的数据) · [接入 AI 助手](#接入-ai-助手) · [开发文档](#开发文档)

OpenHealthAgent 是面向个人和家庭的自托管健康工具。iPhone 上的 **HealthBridge** 只读取你授权的 Apple 健康数据。你可以在 **OpenHealthMac** 查看睡眠分期、训练记录和每日趋势，也可以通过 MCP 或 CLI 接入自己的 AI 助手。

项目目前需要从源码构建。查看数据无需配置模型。仅用于日常健康管理，不提供诊断、用药建议或紧急判断。

## 一份周复盘能看出什么

> 这周比平时走得多吗？睡眠也变长了吗？

下面摘自仓库自带的[合成周报](apps/macos-openhealth/scripts/serve_synthetic_fixture.py)。

| 指标 | 本周 | 上周 | 前 4 周个人基线 |
| --- | ---: | ---: | ---: |
| 日均步数 | 7,420 步（7 天） | 6,910 步 | 6,850 步（26 天） |
| 每晚平均睡眠 | 7.2 小时（6 晚） | 7.0 小时 | 7.0 小时（24 晚） |

与前 4 周相比，本周日均多走 **570 步**，每晚平均多睡 **12 分钟**。有一晚没有记录，所以睡眠均值只算了六晚。Mac 上还能查看 12 周趋势，图中会区分实测零值和缺失数据。

## 在 Mac 上体验示例

准备 macOS 14 或更高版本、Swift 6 工具链和 Python 3。示例只在本机运行，无需 iPhone、健康数据授权、中转服务或模型密钥。

在**第一个终端**下载源码并启动示例服务。保持服务运行。

```bash
git clone https://github.com/shuanzi/OpenHealthAgent.git
cd OpenHealthAgent
python3 apps/macos-openhealth/scripts/serve_synthetic_fixture.py --weekly-review
```

打开**第二个终端**，进入刚下载的 `OpenHealthAgent` 仓库根目录，启动 Mac 应用。

```bash
OHA_DESKTOP_CONFIG="$PWD/apps/macos-openhealth/dist/synthetic-desktop-read.json" \
  swift run --package-path apps/macos-openhealth OpenHealthMac
```

按 **⌘7** 打开「Agent 协作」，在「简报与记录」中选择「2026 年第 49 周健康复盘」。体验结束后退出应用，在第一个终端按 `Ctrl+C` 停止服务。

## 接入自己的数据

个人和家庭可以使用同一套流程。每位成员的手机单独配对，数据保存在 Mac 上同一个 SQLCipher 加密数据库中，按成员隔离。机主可以在 Mac 上切换成员、管理设备和撤销授权。

1. **准备 Mac 和 HTTPS 中转服务。** 按[依赖与签名说明](docs/deployment/relay_mac_processor.md#依赖与签名)准备 Python 3.12、SQLCipher 和签名的钥匙串组件。按 [Mac 构建与配对指南](apps/macos-openhealth/README.md)启动应用，通过欢迎向导创建仓库，配置并验证[中转服务](docs/deployment/family_warehouse_and_agent_runbook.md)。
2. **配对 iPhone。** 用 Xcode 在 iOS 17 或更高版本的真机上构建并安装 [HealthBridge](apps/ios-healthbridge/README.md#家庭健康仓库首次设置)。在 Mac「家庭与管控」中生成邀请，用手机选择读取范围并扫码，两端核对六位短码后确认。
3. **确认首次入库。** 在 Mac「同步与审计」中查看入库记录。iOS 决定[后台同步](apps/ios-healthbridge/README.md#事件驱动后台自动同步-phase-1adr-0012)的唤醒时机，首次同步或补齐历史记录时建议让 HealthBridge 保持在前台。

**数据在哪里解密？** iPhone 先加密再上传。中转服务暂存密文和必要的投递信息，不持有正文解密密钥。Mac 主动取回数据，在本地解密、入库并签发回执。手机验证回执后才移除待传批次，所以中转已收件时，Mac 仍可能尚未入库。[了解中转协议](contracts/post_p6_ciphertext_relay.md)

## 接入 AI 助手

在 Mac 上为指定成员签发凭据，按需选择指标和权限。按照 [Personal Agent 接入指南](packages/openhealth-agent-skill/README.md) 配置 MCP 或 CLI。使用 CLI 时，先设置 `PATH`、服务地址和凭据，再用下面三条命令核对权限、查看最近同步时间、读取上一个完整周的复盘数据。

```bash
openhealth-cli profile
openhealth-cli freshness
openhealth-cli weekly-review-context
```

- **可见范围**由成员凭据决定。助手通过 API 查询，不能直接读取数据库。原始样本访问默认关闭。接入外部助手前，请确认它会把获准读取的数据发送到哪里。
- **简报与记忆**可以分别授权写入。开启[定时协作](contracts/agent_daily_schedule_v1.md)后，Mac 通过 Webhook 发送不含健康正文的事件，由外部助手查询数据、生成并归档简报。定时协作默认关闭。

## 开发文档

| 想了解的内容 | 入口 |
| --- | --- |
| 当前可用范围和待验证项 | [项目状态](docs/STATUS.md) · [文档导航](docs/README.md) · [历史 MVP 发布限制](docs/p6_release_gate_checklist.md) |
| 数据流与权限 | [架构地图](ARCHITECTURE.md) · [家庭与 Agent 契约](contracts/family_warehouse_and_agent_v1.md) · [周复盘与记忆](contracts/insights_longevity_and_memory_v1.md) |
| 源码与测试 | [iOS](apps/ios-healthbridge/README.md#自动化验证) · [macOS](apps/macos-openhealth/README.md#构建与测试) · [health-server](services/health-server/) · [RelaySecurity](packages/relay-security/README.md) · [OpenClaw 插件](packages/openclaw-health/README.md) |

在 Python 3.12 虚拟环境中运行文档检查。

```bash
python3 -m pip install -r requirements-dev.txt
make docs-check
```

更多检查见 [Makefile](Makefile)。`make test` 需要 Node.js，在安装了 Xcode 的 Mac 上默认使用 iPhone 15 Pro / iOS 17.2 模拟器。Mac 和 RelaySecurity 的 Swift 测试需单独运行，真实加密存储测试还需安装 SQLCipher 依赖。

## 开源许可证

OpenHealthAgent 采用 [Apache License 2.0](LICENSE)。第三方依赖沿用各自的许可证。软件许可不授予任何人访问或使用个人健康数据的权利。

Copyright 2026 OpenHealthAgent contributors
