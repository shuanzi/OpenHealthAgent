# 健康助手产品方案决策日志

版本：v0.7  
状态：已确认第 0 阶段、第 1 阶段、第 2 阶段、第 3 阶段、第 4 阶段、第 5 阶段、第 6 阶段；第 7 阶段本轮不进入

---

## 决策状态说明

- Confirmed：已确认，后续不直接覆盖。
- Proposed：提出但未确认。
- Changed：已通过后续变更决策调整。

---

## 第 0 阶段：产品边界与架构方向

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 0.1 | Confirmed | 产品形态选 iOS 采集 App + Mac / 本地主机仓库 + OpenClaw | 避免早期云端合规成本，同时支持 OpenClaw 智能层 |
| 0.2 | Confirmed | MVP 是 wellness / self-management，不做医疗诊断 | 降低监管、审核和安全风险 |
| 0.3 | Confirmed | 本地仓库第一版部署在 Mac，之后扩展 NAS / home server | 优先匹配本地智能和开发效率 |
| 0.4 | Confirmed | MVP 采集活动、运动、睡眠、心率趋势、体重；暂缓高敏感数据 | 控制隐私和解释风险 |
| 0.5 | Confirmed | OpenClaw 第一版只读，不能写 HealthKit，不能直接读原始 DB | 最小权限原则 |
| 0.6 | Confirmed | 使用自研 health skill，开启 sandbox / allowlist，不使用第三方健康 skill | 控制工具与数据访问边界 |
| 0.7 | Confirmed | 本地仓库主技术选 SQLite / SQLCipher，分析缓存后续再加 DuckDB / Parquet | 轻量、可加密、可迁移 |

---

## 第 1 阶段：Apple Health 数据采集层

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 1.1 | Confirmed | iOS App 定位为轻量 HealthKit 采集器，不做主健康 App | 聚焦采集、授权和同步 |
| 1.2 | Confirmed | 权限策略采用分组授权，核心数据默认推荐，敏感数据暂缓 | 避免过度索权 |
| 1.3 | Confirmed | 采集方式采用首次历史采集 + 后续增量采集 + 手动重新同步 | 兼顾完整性和持续性 |
| 1.4 | Confirmed | 同步方式采用 iPhone 本地 Outbox → Mac Ingestion API | 支持断网、重试和断点续传 |
| 1.5 | Confirmed | 实时性不做医疗级承诺，只做尽力同步 | 避免错误产品承诺 |
| 1.6 | Confirmed | 第一版不写 HealthKit，只读 | 降低审核和数据污染风险 |

---

## 第 2 阶段：本地健康仓库设计

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 2.1 | Confirmed | 仓库定位为本地可信数据底座，不是 AI 记忆库 | 避免 OpenClaw 与数据底座混淆 |
| 2.2 | Confirmed | 主存储采用 SQLite + SQLCipher | 延续第 0 阶段技术路线 |
| 2.3 | Confirmed | 分层采用 Core Store + Summary Store + Insight Store | 保持框架清晰，避免过度设计 |
| 2.4 | Confirmed | 健康事实可追溯，派生结果可重建 | 保障数据质量和解释可信度 |
| 2.5 | Confirmed | OpenClaw 只通过 Health Query API 访问，不直接读 DB | 建立智能层安全边界 |
| 2.6 | Confirmed | 第一版只允许 summary / trend / baseline / report 类查询 | 限制 AI 读取范围 |
| 2.7 | Confirmed | 禁止 raw export、write、delete、share、notify、diagnosis | 控制高风险能力 |
| 2.8 | Confirmed | 第一版暂不做备份 | 按用户修改确认，避免 MVP 过度承诺备份 / 恢复能力 |

---

## 第 3 阶段：OpenClaw 智能层产品与安全设计

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 3.1 | Confirmed | OpenClaw 是智能解释层，不是数据底座或医疗决策层 | 明确责任边界 |
| 3.2 | Confirmed | MVP 只设一个专用 health-assistant agent | 避免多 agent 早期复杂化 |
| 3.3 | Confirmed | 仓库发轻事件，OpenClaw 按权限拉取 context，不推 raw data | 减少敏感数据暴露 |
| 3.4 | Confirmed | 只用自研 local-health-warehouse skill 和专用只读工具 | 控制工具面和 skill 供应链风险 |
| 3.5 | Confirmed | 默认只给聚合、最小化、带范围的健康上下文 | 降低模型输入敏感度 |
| 3.6 | Confirmed | 默认不向外部模型发送健康上下文；cloud mode 需显式开启 | 保护用户信任边界 |
| 3.7 | Confirmed | 只做 wellness / self-management，不做诊断、用药、紧急判断 | 延续第 0 阶段医疗边界 |
| 3.8 | Confirmed | 所有健康 tool 调用和 insight 生成进入 audit_log；禁止自动分享 | 支持审计和用户控制 |

---

## 第 4 阶段：健康洞察产品体验

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 4.1 | Confirmed | 产品体验定位为 insight-first，不做复杂健康仪表盘 | 聚焦用户可理解和可行动的洞察 |
| 4.2 | Confirmed | iOS 负责授权 / 同步，Mac 本地界面 + OpenClaw 负责洞察体验 | 避免 iOS 采集器变成复杂主 App |
| 4.3 | Confirmed | MVP 模块包括 Today Brief、Weekly Review、Workout Review、Sleep Review、Trend Q&A、Insight Inbox | 控制第一版功能边界 |
| 4.4 | Confirmed | 每条 insight 固定包含观察、证据、解释、建议、信心和反馈 | 保证可解释、可追溯、可纠错 |
| 4.5 | Confirmed | Inbox-first，默认不推送健康判断；只允许可选的“报告已生成”提醒 | 降低打扰和误导风险 |
| 4.6 | Confirmed | 第一版不做全局健康分，只做趋势、baseline、信心等级和维度标签 | 避免制造过度确定感 |
| 4.7 | Confirmed | 只做目标、偏好和报告频率个性化；不自动推断疾病或心理状态 | 控制敏感推断风险 |
| 4.8 | Confirmed | 输出语气非诊断、非恐吓、基于 baseline，遇到高风险症状建议寻求专业帮助 | 延续 wellness / self-management 边界 |

---

## 第 5 阶段：隐私、安全、合规与审核边界

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 5.1 | Confirmed | 隐私姿态采用 local-first，默认不联网、不云同步、不外发健康上下文 | 把隐私作为产品能力，而不是设置项 |
| 5.2 | Confirmed | 数据用途限制为用户直接受益的健康管理，不用于广告、营销、数据经纪或画像 | 匹配 HealthKit 和健康数据审核边界 |
| 5.3 | Confirmed | 用户控制包括授权说明、暂停同步、撤销、删除本地仓库、导出；备份仍不在 MVP 内 | 区分数据权利和备份能力 |
| 5.4 | Confirmed | 本地安全采用加密数据库、Keychain 密钥引用、设备配对、HMAC / token、本地网络或 Tailscale | 保护 iOS 到本地仓库链路 |
| 5.5 | Confirmed | OpenClaw 默认只使用本地模型 / 本地上下文；cloud mode 必须显式开启并最小化上下文 | 控制 AI 数据外发风险 |
| 5.6 | Confirmed | App Store 审核包包含隐私政策、HealthKit 用途说明、App Privacy 信息、SDK / Privacy Manifest 检查 | 降低审核不确定性 |
| 5.7 | Confirmed | MVP 不做健康研究、临床记录、儿童场景、紧急告警、医生协作或保险 / 雇主福利场景 | 避免进入高合规复杂度区域 |
| 5.8 | Confirmed | 所有健康查询、insight 生成、导出、删除、cloud mode 开启都进入审计并需要清晰用户动作 | 保证可追踪和可解释 |


---

## 第 6 阶段：生产工程与发布架构

| ID | 状态 | 决策 | 说明 |
|---|---|---|---|
| 6.1 | Confirmed | MVP 拆为 iOS HealthBridge App、Mac health-server、OpenClaw health package | 保持三层职责清晰，避免 iOS 或 OpenClaw 过度膨胀 |
| 6.2 | Confirmed | 采用 Webhook + Outbox + OpenClaw 拉取 context，不在 MVP 引入 Redis / NATS | 兼顾实现速度、可靠性和边界控制 |
| 6.3 | Confirmed | Internal Alpha 用 LAN，Private Beta 用 LAN / Tailscale，Mac 侧先支持 Docker Compose / 本地服务 | 控制部署复杂度，避免公网暴露 |
| 6.4 | Confirmed | 数据质量门槛包括幂等、去重、单位 / 时区标准化、删除 tombstone、summary 可重建、insight 可追溯 | 先保证数据可信，再生成洞察 |
| 6.5 | Confirmed | fixture、contract、migration、aggregation、OpenClaw tool、隐私安全、端到端测试进入发布门槛 | 把生产风险前置到测试阶段 |
| 6.6 | Confirmed | 提供本地诊断面板和审计日志；默认不上传外部 telemetry 或健康 payload | 兼顾可诊断和隐私边界 |
| 6.7 | Confirmed | 发布节奏为 Internal Alpha → Private Beta → Limited MVP；公开 App Store 发布放在隐私和审核材料稳定之后 | 降低一次性公开发布风险 |
| 6.8 | Confirmed | Event Bus、NAS、备份 / 恢复、cloud mode、多用户均作为 MVP 后独立阶段决策 | 防止 MVP 工程范围失控 |


---

## 本轮明确不进入的阶段

第 7 阶段“商业化、路线图与 MVP 范围冻结”不进入本轮讨论与实现。第一个 MVP 的任务包仅服务工程实现，不新增商业化、增长或长期路线图决策。
