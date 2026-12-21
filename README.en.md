<p align="center">
  <img src="apps/brand/still-chamber/openhealth-mac.svg" width="96" alt="OpenHealth Mac">
</p>

<h1 align="center">OpenHealthAgent</h1>

<p align="center">
  Explore Apple Health trends on your Mac and optionally connect your AI assistant for weekly reviews.
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

[Try the demo](#try-the-demo-on-a-mac) · [Connect your iPhone](#connect-your-iphone) · [Connect an AI assistant](#connect-an-ai-assistant) · [Developer resources](#developer-resources)

OpenHealthAgent is a self-hosted health tracker for individuals and families. **HealthBridge** on iPhone reads the Apple Health data you choose to share. **OpenHealthMac** lets you browse sleep stages, workouts, and daily trends. You can also connect your own AI assistant over MCP or the CLI.

Build the apps from source. Browsing your data requires no AI model. The project is for personal wellness tracking and does not provide diagnoses, medication advice, or emergency assessments.

## What can a weekly review tell you?

> Did I walk more than usual this week? Did I sleep longer, too?

Here’s an excerpt from the [sample report](apps/macos-openhealth/scripts/serve_synthetic_fixture.py) built into the demo. All values are synthetic.

| Metric | This week | Last week | Previous 4 weeks |
| --- | ---: | ---: | ---: |
| Average daily steps | 7,420 (7 days) | 6,910 | 6,850 (26 days) |
| Average nightly sleep | 7.2 h (6 nights) | 7.0 h | 7.0 h (24 nights) |

That’s **570 more steps per day** and **12 more minutes of sleep per recorded night** than the four-week baseline. One night had no data, so the average uses six nights. The Mac app also shows 12 weeks of trends and distinguishes recorded zeros from gaps in coverage.

## Try the demo on a Mac

You’ll need macOS 14 or later, a Swift 6 toolchain, and Python 3. The demo runs locally without an iPhone, HealthKit permissions, a relay, or a model API key.

**Terminal 1** · Clone the repository and leave the sample data service running.

```bash
git clone https://github.com/shuanzi/OpenHealthAgent.git
cd OpenHealthAgent
python3 apps/macos-openhealth/scripts/serve_synthetic_fixture.py --weekly-review
```

**Terminal 2** · Run the following from the root of the cloned `OpenHealthAgent` repository.

```bash
OHA_DESKTOP_CONFIG="$PWD/apps/macos-openhealth/dist/synthetic-desktop-read.json" \
  swift run --package-path apps/macos-openhealth OpenHealthMac
```

The app interface is in Chinese. Press **⌘7** to open **Agent 协作** (Agent). Under **简报与记录** (Briefings and records), select **2026 年第 49 周健康复盘** (Week 49 review). When you’re done, quit the app and press `Ctrl+C` in Terminal 1.

## Connect your iPhone

Use the same setup for one person or a family. Pair each member’s phone separately. The Mac stores records in one SQLCipher-encrypted database and separates them by member. The owner can switch between members, manage devices, and revoke access.

1. **Set up your Mac and an HTTPS relay.** Follow the [dependency and signing instructions](docs/deployment/relay_mac_processor.md#依赖与签名) for Python 3.12, SQLCipher, and the signed Keychain helper. [Build and launch OpenHealthMac](apps/macos-openhealth/README.md), create a local database in the setup wizard, then configure and verify your [relay](docs/deployment/family_warehouse_and_agent_runbook.md).
2. **Pair your iPhone.** Use Xcode to build and install [HealthBridge](apps/ios-healthbridge/README.md#家庭健康仓库首次设置) on a physical device running iOS 17 or later. Create an invitation under **家庭与管控** (Family management) on the Mac. Choose what to share on the phone, scan the invitation, and check that the six-digit codes match before confirming.
3. **Verify the first import.** Check **同步与审计** (Sync and audit) on the Mac. iOS controls when [background sync](apps/ios-healthbridge/README.md#事件驱动后台自动同步-phase-1adr-0012) runs. Keep HealthBridge in the foreground during the initial import or a large backfill.

**Where is the data decrypted?** The iPhone encrypts each batch before upload. The relay temporarily holds ciphertext and delivery metadata without the decryption key. The Mac retrieves the batch, decrypts it locally, stores it, and signs a receipt. The phone keeps the batch queued until it verifies that receipt. A relay acknowledgment alone confirms only the upload. [Relay protocol](contracts/post_p6_ciphertext_relay.md)

## Connect an AI assistant

Issue a token on the Mac for one member and choose the metrics and permissions it covers. Follow the [Personal Agent guide](packages/openhealth-agent-skill/README.md) to set up MCP or the CLI. Once you’ve configured your `PATH`, server address, and credentials, check the permissions and data freshness, then fetch the last full week of review data.

```bash
openhealth-cli profile
openhealth-cli freshness
openhealth-cli weekly-review-context
```

- **Access** is limited to the member and permissions on the token. The assistant queries the API and has no direct database access. Raw sample access is off by default. Before connecting an external assistant, check where it sends the data it can read.
- **Briefings and memory** have separate write permissions. With [scheduled reviews](contracts/agent_daily_schedule_v1.md) enabled, the Mac sends a webhook containing event metadata only. The external assistant fetches the data, writes the briefing, and archives it. Scheduling is off by default.

## Developer resources

Most linked guides are in Chinese.

| Topic | Resources |
| --- | --- |
| What’s available and what still needs testing | [Project status](docs/STATUS.md) · [Documentation index](docs/README.md) · [Original MVP release criteria](docs/p6_release_gate_checklist.md) |
| Data flow and permissions | [Architecture](ARCHITECTURE.md) · [Family and Agent API](contracts/family_warehouse_and_agent_v1.md) · [Weekly reviews and memory](contracts/insights_longevity_and_memory_v1.md) |
| Source and tests | [iOS](apps/ios-healthbridge/README.md#自动化验证) · [macOS](apps/macos-openhealth/README.md#构建与测试) · [health-server](services/health-server/) · [RelaySecurity](packages/relay-security/README.md) · [OpenClaw plugin](packages/openclaw-health/README.md) |

Run the documentation checks in a Python 3.12 virtual environment.

```bash
python3 -m pip install -r requirements-dev.txt
make docs-check
```

See the [Makefile](Makefile) for additional checks. `make test` requires Node.js. On a Mac with Xcode installed, it targets the iPhone 15 Pro simulator on iOS 17.2 by default. Run the Mac and RelaySecurity Swift tests separately. Tests against encrypted storage also require SQLCipher dependencies.

## License

OpenHealthAgent is licensed under the [Apache License 2.0](LICENSE). Third-party dependencies retain their own licenses. The software license grants no right to access or use personal health data.

Copyright 2026 OpenHealthAgent contributors
