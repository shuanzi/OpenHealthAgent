# OpenHealthAgent 工作交接到 agent-home-repi

交接日期：2026-11-21，北京时间。**实体 iPhone 的正常上传、Mac 入库与独立处理、密文结果回程均已有通过记录；当前只交接，暂不部署 Railway。** 本文是带日期的接手快照，持续状态仍以 [STATUS](../STATUS.md) 为唯一维护入口，验收结论引用原报告，不产生新的业务验收。

## 接手位置与版本

业务仓库是私有的 `shuanzi/OpenHealthAgent`，remote 为 `git@github.com:shuanzi/OpenHealthAgent.git`。本轮已获取远端信息，`origin/main` 为 `fbd661fdd00f8a77d29a80a43bb5d50d45f50c8c`。交接文档位于独立工作树：

```text
~/Documents/code/.worktree/OpenHealthAgent-agent-home-handoff
branch: codex/agent-home-repi-handoff
base: fbd661fdd00f8a77d29a80a43bb5d50d45f50c8c
handoff: docs/handoffs/2026-11-21-agent-home-repi.md
```

截至 2026-11-21 交接快照时点，本交接文档及其导航登记为本地未提交产物，未开 PR。下一会话若不共享本机文件系统，应由用户提供这份文档，并确认对私有业务仓库的访问和实际 checkout；不能只凭本文中的本机路径继续。

用户称目标为 `agent-home-repi`。本机找到的候选是 `~/vibecoding/agent-home-repo`，remote 为 `shuanzi/agent-home-repo`，核对时处于干净的 `codex/fix-home-shared-entries` 分支。名称差异需接手时确认，本文不更名、不搬迁业务代码、不修改 Home，不代表聊天或任务已迁移。

Home 已登记 OpenHealthAgent。先读其 `AGENTS.md`、`docs/agent-guidelines.md`，委派时再读 `docs/codex-collaboration.md`；其 `templates/HANDOFF.md` 是通用交接模板。Home 负责跨仓库入口，项目源码、合同、产品 Skill、私有配置和证据继续由 OpenHealthAgent 维护。

在候选 Home 中运行 `python3 scripts/home_paths.py resolve OpenHealthAgent`，当前返回 `~/vibecoding/OpenHealthAgent`，该路径仍是旧 UI 分支，**不能把 resolver 的路径等同于最新 main**。已知工作树如下：

| 工作树 | 本轮实读状态与保护要求 |
| --- | --- |
| `~/vibecoding/OpenHealthAgent` | `codex/ios-minna-swiftui`，`db72ad9`，保持原分支，不切换或覆盖 |
| `~/Documents/code/.worktree/OpenHealthAgent-rw4-remote-prep` | 本地 `main` 为 `1104806`，相对本轮 `origin/main` behind 2、ahead 0；保留原未跟踪 `docs/evidence/relay_mac_independent_review.md` |
| `~/Documents/code/.worktree/OpenHealthAgent-phone-results-railway-evidence` | `codex/phone-results-railway-evidence`，`1104806`，为 PR #44 证据工作树 |
| 本文所在工作树 | 基于最新 `fbd661f` 的专属交接分支，截至 2026-11-21 快照时点含本轮待提交交接文档 |

Home 的 `python3 scripts/home_paths.py worktree-root` 当前返回 `~/vibecoding/.worktree`；本任务遵循的既有手工工作树约定为 `~/Documents/code/.worktree`。接手后按届时有效指令确定新工作树位置，已有工作树不自动搬迁。

## 必读输入与架构

按 [文档导航](../README.md)进入，先读业务仓库 `AGENTS.md`、[STATUS](../STATUS.md)、[架构地图](../../ARCHITECTURE.md)及[维护规则](../maintenance.md)。当前技术依据依次为：

1. [0005 密文中转与 Mac 本地处理](../decisions/0005-railway-ciphertext-relay-mac.md)、[0006 手机结果回程](../decisions/0006-relay-phone-results.md)。
2. [中转合同与结果回程章节](../../contracts/post_p6_ciphertext_relay.md)、[中转架构](../relay_mac_architecture.md)。
3. [手机结果技术方案](../deployment/relay_phone_results_proposal.md)、[结果工作包及验收标准](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)。
4. [核心功能与安全门禁清单](../deployment/relay_core_acceptance.md)、[原生 iPhone 入口](../deployment/relay_iphone_native.md)、[Railway 结果远端计划](../deployment/relay_phone_results_remote_plan.md)。

当前目标链路：

```text
iPhone 合成数据 → 受保护 Outbox → 加密信封 → Railway HTTPS 密文队列
Railway 持久收件 A1 → 手机保留原批次
Mac 主动拉取 → 验签/解密 → SQLCipher 事务写事实、任务、入库审计
Mac 签名 A2 → Railway 持久保存 → 手机独立验签后释放对应 Outbox
独立 Mac worker 完成任务 → owner 签名并加密结果 → Railway 短期持久中转
手机按本地已验证 A2 查询单条结果 → 验签/解密 → 显示步数与睡眠摘要
```

Railway 不执行健康数据分析，不持有正文解密、SQLCipher 或端侧回执/结果签名私钥。Mac 主动连接云端，本机任务接口只监听回环。云端结果是否存在、随机标识、时序、长度可关联，属于用户已认可的平台可见性范围；指标、事实日期与处理正文仍在密文中。

A1 仅表示云端持久收件，A2 才表示可靠入库；A2 不表示分析完成。结果缺失不延迟已有效 A2 的释放，也不新增第三级业务确认。启用结果能力的手机先保存受保护 A2 最小查找记录，再释放对应批次。结果协议、期限、缓存和清理以合同为准：云上传密文最多 72 小时，回执/过期标记保留 30 天；未获有效 A2 的手机批次不按年龄自动删除。结果上限为签发后 72 小时且不超过 A2 保留期；手机最多 16 个近期锚点、最长七天及一份已验证加密缓存。

原全云 Railway、Mac mini＋云模型和旧 OpenClaw 单一路线保留历史依据，不能套用它们的部署拓扑或旧工作包状态。通用私网集成已在本地实现，不等于已部署到原 RW2。架构地图中描述旧本地 MVP 的早期表格也不能替代上述当前结果验收记录。

## 已交付与证据归属

| 版本或工作 | 可以确认的内容 |
| --- | --- |
| [PR #43](https://github.com/shuanzi/OpenHealthAgent/pull/43)，运行固定 `ff86caf6d211365c49d12be9bfc5696c9569eea7` | 2026-11-15 实体 Railway 结果闭环的实际源码版本，含 Railway USB 密文导入和远端取证入口 |
| [PR #44](https://github.com/shuanzi/OpenHealthAgent/pull/44)，合并 `110480602b0d1cf39e40c9784eb0f3aa456a4ca6` | 11 月 15 日业务、11 月 17 日清理回读的六份文档；已合并（原交接会话记录其独立子代理及 GitHub 自动审查无发现，仓库内未单存审查日志） |
| [PR #45](https://github.com/shuanzi/OpenHealthAgent/pull/45)，合并 `fbd661fdd00f8a77d29a80a43bb5d50d45f50c8c` | 11 月 19 日仅修改 OpenClaw 包的两份运行时 Markdown，明确 Today Brief 生成责任和高风险固定答复；这不是再次真机或远端验收 |

PR #45 的具体语义：`health_report_write` 按同一会话、同一非空 `request_id` 绑定的聚合 context 生成正文和 provenance，调用方只传 `request_id` 与 `report_type="today_brief"`。输出门呈现本次会话和运行中已写入且通过审计的报告；高风险请求仍逐字使用固定答复。对应文件为 [产品 Skill](../../packages/openclaw-health/skills/local-health-warehouse/SKILL.md)和[专用 workspace 约束](../../packages/openclaw-health/workspace/AGENTS.md)，不能误读成可调用云模型或新增产品功能。

**正常功能已通过，整包仍 PARTIAL。** [实体 Railway 结果记录](../evidence/phone_results_railway_window.md)及[脱敏 JSON 与散列索引](../evidence/phone_results_railway_window.json)保留以下结果：

- 两批实体 iPhone Outbox 均为 `1 → 1 → 0`：待上传、A1 后保留、有效 A2 后释放；Mac 分别实际入 SQLCipher，并有逐条关联审计。
- 每批均先观察到“已入库、等待结果”，随后独立 worker 完成；区分入库完成和分析完成。
- 首份显示 1234 步、睡眠“暂无数据”；第二份显示 1234 步、睡眠 1 小时。第二批等待期间保留第一份有效结果。
- 第二份已发布后停止 Mac owner/worker，手机首次从 Railway 取回第二份；实际截图、持久 A2、任务与密文对应。实体 XCTest 1 项通过、退出 0，USB 传输为密文，无需反复手输上传密钥。
- 必要双入口门禁通过：私网 42 项、公网 28 项、两侧核对与撤销检查。HMAC、防重放、归属隔离、有效 A2 才释放、SQLCipher 和日志可见范围保持原报告边界。

RM1/RM2 已有各自完成记录；RM3、RM4、RM5 与 `RM-PHONE-RESULTS` 整包仍为 `PARTIAL`。原 RW0–RW3 的完成范围和 RW4 的未完成/被部分替代范围保留。P6 发布门槛仍为 `NOT READY`，核心合成闭环通过不等于真实数据或公开发布就绪。

## 运维清理与尚未证实事项

下列均为 **11 月 17 日最后一次平台回读**，本轮 11 月 21 日未访问 Railway 或 GitHub App 管理页，不能当成今天的实时状态。

- 6 小时／$1 窗口从 11 月 15 日 22:50:55 开始，截止 11 月 16 日 04:50:55。业务最后部署在开窗后 35 分 55.480 秒停止。
- 项目删除审计为 11 月 17 日 10:06:26.414，晚于截止 29 小时 15 分 31.414 秒；GitHub App 卸载为 10:08:55，晚于截止 29 小时 18 分钟。运维清理时效未达标，不能因业务已停或费用很低而记为通过。
- 活动项目移除、原环境不可查、六个部署/实例均 `REMOVED`，旧入口返回 404；元数据仍可读。卷实例仍是 `READY`、`deletedAt=null`、`isPendingDeletion=false`，删除和物理回收未证实。项目的未来 `deletedAt` 标记不是实际删除事件或物理擦除证明。
- 本轮 GitHub 安装、对应用户授权、临时 Railway SSH 已撤销，端侧合成 scope、临时密钥和数据已按范围读回清理。原 RW2 与开窗前基线一致；不得删除、重部署或调整原 RW2。
- 当时项目累计资源用量约 $0.000575，其中卷约 $0.000305；这不是最终账单，最终费用仍待平台确认。
- GitHub 安装曾短时为 All repositories，部署前已收窄并回读为单仓库；无法证明该短时平台是否读取其他仓库。后续授权必须回读实际安装范围，不能以点击选项代替验证。

Trial 私有源码构建只是合成验收例外，保留私有仓库及固定审核提交、关闭分支自动部署，不公开源码或镜像。正式目标仍是私有固定 digest 镜像及构建环境不持有 DB key。sealed variable 对 builds 和 deployments 可见，不能称“仅运行时”。可见泄露检查仅覆盖已观察范围（13 条云端日志流共 465 行扫描 6 项合成 HMAC 均零命中；11 个可读运行文件仅扫描手机阶段 2 项 HMAC 零命中，未覆盖控制阶段 4 项 HMAC；未取得完整镜像层），零命中不证明平台从未取得密钥或具备完整镜像层隔离。Edge Rules 首轮暂缓；即使以后启用，同环境直连 8080 仍必须应用 HMAC、防重放和归属校验。

## 原始证据的保存边界

据 11 月 21 日原交接会话记录，11 月 17 日曾核对 72 项原始工件散列并完成文档和镜像检查（仓库内保留对应 72 项脱敏散列索引，未单存当日复算日志）；该历史结论原样保留。**11 月 21 日检查发现以下三个临时根目录均不存在：**

```text
/private/tmp/oha-rm5-results-window.evpmxz7W
/private/tmp/oha-railway-iphone-fixed.SaBL61sl
/private/tmp/oha-rm5-mac-profile.MwZbVaRh
```

仓库内 MD、脱敏 JSON、工件路径及散列索引仍可读取，但原日志、真机截图、签名产物及原生会话不能从上述路径重读。本次未重新验证 72 个原工件，也未把原始证据迁入 Home。散列索引本身不能重建丢失的内容；如后续需新的原始证明，应另行规划取证，不改写历史记录。已删除的一次性密钥和旧 session 不复用、不从附件或聊天恢复。

## 后续顺序与执行边界

| 顺序 | 接手动作与完成条件 |
| --- | --- |
| 1. 恢复上下文 | 确认 Home 名称与实际目录，读取两仓库规则，核对业务仓库 remote、HEAD、分支和现有修改；读本文及 STATUS/合同。首轮输出四类现状与下一步最小计划，不自动开始部署或产品开发。 |
| 2. 收尾运维事项 | 在可用、已授权的只读能力下，核查旧窗口卷删除/物理回收与最终账单；记录实际观察时间和结果。只读无法证明就继续待核实，不恢复被删项目、不重建服务、不借此删除 RW2。 |
| 3. 补正常功能覆盖 | 实体“实际零值”与缺少指标的差别仍缺真机取证。先检查已有本地/模拟器证据和入口是否足够，再提出最小补验方案；不把完整异常/压力/长期证据设为正常功能通过前置条件。 |
| 4. 新业务任务 | 按用户下一项明确目标和当前授权推进。真实数据、模型接入、持续运行、部署或扩大产品范围分别确认，不由本交接文档推导授权。 |

**统一后置**：D01–D10 断网重试、前后台/重开、崩溃重启、重部署持久性、业务重复投递/幂等冲突、回执丢失、租约竞争到期、队列/回执过期重投、容量不足；Mac 睡眠恢复及 iPhone 首次解锁前继续暂缓。历史通过不重复执行，未执行保留 `NOT_RUN`，不阻塞已交付正常闭环的独立结论。

持续使用合成数据、一次性测试密钥、零业务模型调用。HMAC、防重放、密钥隔离、公私网、SQLCipher、有效 A2 才释放不可放宽。不要访问真实 HealthKit 或其他健康数据源，不引入医疗诊断/用药/紧急判断、第三方健康 Skill、遥测或第三方自动通知。

此前 6 小时／$1 窗口已结束，本次不创建资源、不部署、不安装 GitHub App、不登记 SSH key。新窗口需用户确认并实时核对配额、余额、固定审核 SHA、有效签名、实体 XCTest 启动与 Mac Keychain，以及具体清理 allowlist；历史的 Trial 余额和签名有效期不能复用。连接器或自动审批拒绝时先诊断并报告，不换工具绕过拒绝。

## 实现与复验入口

| 目的 | 入口与副作用 |
| --- | --- |
| 静态文档核验 | `make docs-check contract-mirrors`；仅本地文档/测试，不部署。环境依赖见 `requirements-dev.txt`，缺失时在隔离环境安装 |
| 协议与持久任务 | `services/health-server/health_server/relay_queue.py`、`relay_api.py`、`mac_store.py`、`mac_jobs.py`、`mac_results.py`；[Mac 运行说明](../deployment/relay_mac_processor.md) |
| 手机状态与结果 | `packages/relay-security/Sources/RelayPhone/PhoneOutbox.swift`、`packages/relay-security/Sources/RelayPhone/PhoneResultStore.swift`、`apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift`、`apps/ios-healthbridge/HealthBridge/UI/SyncStatusView.swift` |
| 本地结果联调 | `scripts/phone_results_native_check.py`、`phone_results_local_gate.py`；会构建、创建合成密钥/库或本地容器，先读 [结果方案](../deployment/relay_phone_results_proposal.md)，不是纯只读检查 |
| 实体原生入口 | `scripts/rm5_iphone_core.py` 的 `build/configure/run/snapshot-queued/fetch/report`，步骤见 [iPhone runbook](../deployment/relay_iphone_native.md)；涉及签名、设备安装与合成 scope，需有效设备授权和当前任务范围 |
| 双批 Mac 协调 | `scripts/phone_results_mac_session.py`；会操作原生 Keychain、SQLCipher、owner/worker 和限定清理，不直接套用旧 session |
| 远端双入口与读回 | `scripts/phone_results_remote_probe.py` 的各阶段、`phone_results_remote_readback.py`；只在未来已批准窗口及其新环境内执行，探针本身会写入控制数据 |

常见排障边界：Mac 原生 Keychain `-25308` 先核对实际运行会话、登录/解锁与系统错误；不可降级文件 key、明文库或独立文件钥匙串来冒充同等级验收，也不反复要求用户锁屏。Mac 锁屏与 Keychain 锁定不是等价条件。Apple Development 证书、profile、entitlement、bundle 与设备都需实时核验；过往成功构建不是当前可安装证据。真机优先使用已交付的有线 USB HPKE 密文导入，避免反复手输 43 字符密钥；手机 USB 导入路径的一次性上传密钥明文不进入聊天、XCTest `typeText`、argv、进程环境、剪贴板或日志。这不改变已认可的 Railway HMAC sealed 配置范围。

用户要求由子代理推进具体任务，主代理协调、裁决和最终验收。用独立只读 subagent 审查，不使用 `codex-thread-orchestration` 来做代码审查。实现按工作包提交、修复可执行审查意见；PR 创建/合并等外部动作以当前授权为准。未来报告继续分别列“核心业务功能”“安全门禁”“后置异常与恢复”“运维与清理”。

## 可直接粘贴的接手提示词

```text
请接手 OpenHealthAgent 项目。先阅读这份交接文档：
~/Documents/code/.worktree/OpenHealthAgent-agent-home-handoff/docs/handoffs/2026-11-21-agent-home-repi.md

我希望从 agent-home-repi 的统一入口继续。当前发现的候选目录是 ~/vibecoding/agent-home-repo，请先核对名称和实际目录；不要把业务源码或私有配置搬入 Home。阅读 Home 的 AGENTS.md 和协作规则，按 resolver 定位 OpenHealthAgent 后核对真实 Git 分支；它当前解析到旧 UI checkout，不能直接当作 main。

本轮业务基线 origin/main 为 fbd661f（PR45）；交接工作树基于该版本。PR43 的 ff86caf 是已完成实体 Railway 结果闭环的实际运行版本；PR44 的 1104806 提交了验收记录。请先获取当前基线再判断是否有新变化，保留现有修改及未跟踪文件，不 reset 或覆盖旧工作树。

实体 iPhone 两批正常闭环与密文结果回程已 PASS，RM3/RM4/RM5 和手机结果整包仍 PARTIAL。保留清理超窗、卷删除/物理回收和最终账单待确认；原交接会话记录11月17日原工件散列核对通过，11月21日三个临时原始证据目录已不存在，不得宣称重新复核或迁移了原始日志/截图。

继续由子代理执行，你负责协调与最终验收，独立只读 subagent 审查。保持合成数据、一次性测试密钥、零业务模型调用；异常与恢复、Mac 睡眠和 iPhone 首次解锁前后置。暂不创建资源或部署 Railway，不复用已结束的6小时/$1授权，原RW2不动，不扩大产品范围。

请先完成上下文、基线和剩余事项核对，按核心功能、安全门禁、后置异常恢复、运维清理分别汇报，并提出下一步最小计划。不要直接重跑历史验收、启用模型或开始远端窗口。
```

若新会话没有本文的本机路径，请先提供本文及私有仓库访问位置，再执行接手核对。
