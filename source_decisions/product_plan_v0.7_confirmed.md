# 健康助手产品方案

版本：v0.7  
状态：已确认第 0 阶段、第 1 阶段、第 2 阶段、第 3 阶段、第 4 阶段、第 5 阶段、第 6 阶段；第 7 阶段本轮不进入  
项目：Apple Health 数据采集层 + 本地健康仓库 + OpenClaw 智能层

---

## 0. 文档工作方式

本方案采用“阶段确认 + 增量 patch + 决策日志”的方式推进。

原则：

1. 每个阶段只锁定少量关键产品与架构决策。
2. 已确认内容默认不再重写。
3. 后续如需改变前序结论，必须新增变更决策，并在 patch 中显式记录。
4. 主文档保持框架级，不沉入过早的实现细节。
5. 决策优先服务生产级产品，而不是一次性 PoC。

---

## 1. 总体产品定位

产品定义为：

> 本地优先的个人健康智能助理：从 Apple Health 读取用户授权的健康、运动、睡眠与身体趋势数据，建立本地健康仓库，并通过 OpenClaw 提供解释、趋势分析、日报、问答和行动建议；不做医疗诊断，不替代医生，不做广告，不出售数据。

核心三层：

```text
Apple Health / HealthKit
        ↓
iOS 采集 App
        ↓
本地同步通道
        ↓
Mac / 本地主机健康仓库
        ↓
只读 Health Query API
        ↓
OpenClaw 智能层
```

---

## 2. 第 0 阶段：产品边界与架构方向

### 2.1 产品形态

第一版采用：

```text
iOS 采集 App + Mac / 本地主机健康仓库 + OpenClaw 智能层
```

暂不采用纯云端 SaaS，也不采用只依赖 Apple Health 导出文件的离线工具。

### 2.2 医疗边界

MVP 定位为 wellness / self-management 产品，不做医疗诊断。

允许：

```text
趋势解释
睡眠 / 运动 / 心率模式分析
个人基线比较
异常提醒的非诊断解释
生活方式建议
和医生沟通前的信息整理
```

不允许：

```text
疾病诊断
用药建议
治疗方案
紧急医疗判断
根据健康数据直接下医学结论
自动通知第三方
```

### 2.3 本地仓库部署

第一版本地健康仓库部署在 Mac。后续可扩展到 NAS / home server。

### 2.4 MVP 数据范围

默认采集：

```text
活动：步数、距离、活动能量、运动分钟、站立相关指标（如可用）
运动：workouts、运动类型、开始 / 结束时间、距离、能量、心率摘要
睡眠：睡眠阶段 / 睡眠区间、入睡、醒来、总睡眠时长、睡眠规律性
心血管趋势：心率、静息心率、HRV、VO2 max、步行心率均值（如可用）
身体指标：体重、BMI、体脂率（如可用）
```

暂缓采集：

```text
临床记录 / FHIR
药物
检验报告
ECG 原始细节
血糖
血压
月经周期
心理健康问卷
症状记录
定位数据
```

### 2.5 OpenClaw 访问边界

OpenClaw 第一版只读。

OpenClaw 不直接读取 HealthKit，不直接写健康仓库，不直接访问原始全量数据库文件，只能通过本地 Health Query API 获取经过权限控制、脱敏或聚合后的数据。

### 2.6 OpenClaw 技能策略

第一版采用：

```text
专用 health assistant agent
自研 health skill
显式 allowlist
sandbox
只读本地 API
默认禁止第三方健康 skill
默认禁止网络上传健康数据
所有查询进入审计日志
```

### 2.7 仓库技术路线

第一版采用：

```text
主仓库：SQLite + SQLCipher
分析缓存：先用 SQLite summary table，后续再评估 DuckDB / Parquet
```

不在 MVP 引入复杂时间序列数据库。

### 2.8 第 0 阶段已确认决策

| 编号 | 决策 |
|---|---|
| 0.1 | 产品形态选 iOS 采集 App + Mac / 本地主机仓库 + OpenClaw |
| 0.2 | MVP 是 wellness / self-management，不做医疗诊断 |
| 0.3 | 本地仓库第一版部署在 Mac，之后扩展 NAS / home server |
| 0.4 | MVP 采集活动、运动、睡眠、心率趋势、体重；暂缓临床记录、药物、检验、定位 |
| 0.5 | OpenClaw 第一版只读，不能写 HealthKit，不能直接读原始 DB |
| 0.6 | 使用自研 health skill，开启 sandbox / allowlist，不使用第三方健康 skill |
| 0.7 | 本地仓库主技术选 SQLite / SQLCipher，分析缓存后续再加 DuckDB / Parquet |

---

## 3. 第 1 阶段：Apple Health 数据采集层

### 3.1 采集层定位

Apple Health 采集层只负责：

```text
1. 请求用户授权
2. 从 HealthKit 读取用户授权的数据
3. 做本地队列与增量同步
4. 把数据安全地交给 Mac 本地健康仓库
```

它不负责：

```text
1. 做健康结论
2. 做诊断
3. 做复杂 AI 分析
4. 做云端同步
5. 写回 HealthKit
```

第一版 iOS App 是轻量采集器、权限控制台和同步状态面板，不是完整健康 App。

### 3.2 采集策略

采用：

```text
首次授权后：历史数据初始化采集
日常使用：增量采集
异常情况：用户可手动触发重新同步
```

第一版不承诺实时医疗监控，只承诺尽力同步：

```text
用户打开 App 时同步
系统允许后台唤醒时同步
用户可手动同步
Mac 显示最后同步时间
```

### 3.3 权限设计

采用分组授权，不在首次启动时过度索取。

第一层核心授权：

```text
运动与活动
睡眠
心率与体能
身体指标
```

第二层暂不默认开启：

```text
血压
血糖
ECG
药物
症状
临床记录
月经周期
心理健康问卷
定位相关数据
```

### 3.4 授权体验

三步引导：

```text
Step 1：说明连接 Apple Health 的价值与本地优先原则
Step 2：按用户可理解的数据组申请授权
Step 3：显示同步状态、已授权项目、未授权项目、本地仓库连接状态
```

同步状态页必须存在，承担用户信任和问题排查双重作用。

### 3.5 同步架构

采用本地事件队列模型：

```text
HealthKit
   ↓
iOS Reader
   ↓
Local Outbox
   ↓
Encrypted Sync Channel
   ↓
Mac Ingestion API
   ↓
Local Health Warehouse
```

Outbox 负责：

```text
暂存待同步数据
记录同步状态
失败重试
避免重复上传
支持断点续传
支持用户手动重新同步
```

核心原则：

> 采集层向仓库发送事件，仓库负责规范化、去重、汇总和索引。

### 3.6 删除与变更处理

采集层必须支持：

```text
新增样本
更新样本
删除样本
数据源变化
权限变化
```

产品层只需要表现为：

```text
已同步
部分权限关闭
需要重新授权
检测到历史数据变更，正在更新本地仓库
```

### 3.7 采集层边界

第一版明确：

```text
iOS App 不写入 HealthKit
iOS App 不上传云端
iOS App 不做诊断分析
iOS App 不把 HealthKit 原始数据暴露给 OpenClaw
iOS App 不直接和第三方服务通信
```

### 3.8 第 1 阶段已确认决策

| 编号 | 决策 |
|---|---|
| 1.1 | iOS App 定位为轻量 HealthKit 采集器，不做主健康 App |
| 1.2 | 权限策略采用分组授权，核心数据默认推荐，敏感数据暂缓 |
| 1.3 | 采集方式采用首次历史采集 + 后续增量采集 + 手动重新同步 |
| 1.4 | 同步方式采用 iPhone 本地 Outbox → Mac Ingestion API |
| 1.5 | 实时性不做医疗级承诺，只做尽力同步 |
| 1.6 | 第一版不写 HealthKit，只读 |

---

---

## 4. 第 2 阶段：本地健康仓库设计

状态：Confirmed，已确认

### 4.1 本阶段目标

本地健康仓库是产品的可信数据底座，不是 OpenClaw 的记忆库，也不是临时缓存。

它负责：

```text
接收 iOS 采集层事件
校验和规范化健康数据
处理去重、删除、更新和来源差异
保存加密后的本地数据
生成稳定的日报、周报、趋势和 baseline
向 OpenClaw 提供只读、受控、可审计的查询接口
```

它不负责：

```text
直接访问 HealthKit
直接做医疗诊断
把数据同步到云端
把原始数据库暴露给 OpenClaw
作为第三方 App 的通用数据平台
```

### 4.2 推荐架构

```text
iOS Local Outbox
        ↓
Mac Ingestion API
        ↓
Validation / Normalization
        ↓
Encrypted Core Store
        ↓
Summary & Baseline Builder
        ↓
Read-only Health Query API
        ↓
OpenClaw health skill
```

核心原则：

> 仓库保存可复算的健康事实，AI 层只消费经过边界控制的查询结果。

### 4.3 存储分层

第一版采用三层即可：

```text
Core Store:
- SQLite + SQLCipher
- 保存规范化样本、运动、睡眠、来源、权限、同步状态

Summary Store:
- 仍放在 SQLite 中
- 保存日 / 周汇总、趋势特征、个人 baseline、异常候选

Insight Store:
- 保存 AI 生成的报告、解释、用户确认 / 反馈、审计关联
```

DuckDB / Parquet 暂不进入 MVP 主链路，只作为后续高级分析和导出能力的候选。

### 4.4 数据分区

仓库按数据敏感度和用途分区，而不是只按表分区。

```text
Zone A：系统与密钥引用
- 本地配置
- 设备配对状态
- 加密密钥引用
- 不保存明文健康数据

Zone B：规范化健康事实
- HealthKit 样本
- workouts
- sleep segments
- 数据源与设备信息
- 删除 / 更新事件

Zone C：聚合特征
- 日汇总
- 周汇总
- baseline
- 趋势特征
- 异常候选

Zone D：AI 洞察
- 日报 / 周报
- 问答结果
- 解释链路摘要
- 用户反馈

Zone E：审计日志
- 谁在什么时间查询了什么范围的数据
- OpenClaw tool 调用记录
- 导出、删除、重新同步等高风险操作
```

### 4.5 核心数据对象

第一版只定义这些核心对象，不提前铺开复杂医学模型：

```text
health_sample
health_workout
health_sleep_segment
health_daily_summary
health_weekly_summary
health_baseline
health_source
sync_state
permission_state
insight
feedback
audit_log
```

对象设计重点：

```text
每条健康事实必须有来源
每条样本必须有时间范围
每条汇总必须能追溯到生成窗口
每条 insight 必须能追溯到使用的数据范围
每次 OpenClaw 查询必须进入 audit_log
```

### 4.6 数据真实性与可追溯

仓库不假设所有 Apple Health 数据都完全准确。不同设备、不同 App 可能写入重复或冲突数据。

第一版采用保守策略：

```text
保留 source 信息
保留原始单位与标准化单位
保留 HealthKit sample identifier 或等价唯一键
对重复样本做幂等 upsert
对删除事件做 tombstone 记录
派生汇总可重建
AI insight 不作为健康事实
```

### 4.7 给 OpenClaw 的查询边界

OpenClaw 不直接访问数据库文件，只访问 Health Query API。

第一版允许的查询：

```text
health.summary.daily(date)
health.summary.weekly(start_date, end_date)
health.metric.trend(metric, range, granularity)
health.sleep.report(range)
health.workouts.list(range)
health.baseline.compare(metric, current_window, baseline_window)
health.insight.list(range)
```

第一版默认禁止：

```text
health.raw.export
health.raw.sample_dump
health.write
health.delete
health.share
health.notify_contact
health.medical_diagnosis
```

### 4.8 隐私与安全设计

第一版必须具备：

```text
本地加密存储
Mac 本机访问控制
OpenClaw 只读 API token / local permission gate
高风险操作二次确认
数据导出能力
数据删除能力
审计日志
```

第一版暂不做：

```text
云端备份
多用户家庭账号
医生协作入口
第三方插件市场
自动跨设备同步
```

### 4.9 备份与迁移

第一版暂不做备份能力：

```text
不做云端备份
不做默认本地备份
不做用户手动备份包
不做备份导入 / 恢复流程
不做跨设备恢复
```

迁移只保留最小生产约束：

```text
数据库 schema migration 必须有版本号
MVP 阶段只允许向前兼容的增量迁移
不做破坏性迁移
如后续需要备份 / 恢复能力，必须新增独立变更决策
```

数据导出能力与备份能力分开处理：导出用于用户控制权和可携带性，不作为 MVP 的备份 / 恢复方案。

### 4.10 第 2 阶段已确认决策

| 编号 | 决策 | 结果 |
|---|---|---|
| 2.1 | 仓库定位 | 本地可信数据底座，不是 AI 记忆库 |
| 2.2 | 主存储 | SQLite + SQLCipher |
| 2.3 | 分层 | Core Store + Summary Store + Insight Store |
| 2.4 | 数据原则 | 健康事实可追溯，派生结果可重建 |
| 2.5 | OpenClaw 访问 | 只通过 Health Query API，不直接读 DB |
| 2.6 | 查询范围 | 第一版只允许 summary / trend / baseline / report 类查询 |
| 2.7 | 高风险能力 | 禁止 raw export、write、delete、share、notify、diagnosis |
| 2.8 | 备份策略 | 第一版暂不做备份 |

---


## 5. 第 3 阶段：OpenClaw 智能层产品与安全设计

状态：Confirmed，已确认

### 5.1 本阶段目标

OpenClaw 智能层负责产品的自然语言交互、解释、报告生成、主动提示和用户反馈闭环。

它负责：

```text
读取经过 Health Query API 控制后的健康上下文
解释趋势、异常候选和个人 baseline 变化
生成日报、周报、运动复盘和睡眠复盘
回答用户关于自己健康趋势的问题
把用户反馈写回 Insight Store
在必要时建议用户寻求专业医疗帮助
```

它不负责：

```text
作为健康事实的 source of truth
直接读取数据库文件或 HealthKit
直接写入 HealthKit 或本地健康仓库
直接调用系统 shell / 浏览器 / 邮件 / 通讯工具处理健康数据
做医疗诊断、用药建议或紧急分诊
自动向第三方分享健康信息
```

核心原则：

> OpenClaw 是智能解释层，不是健康数据层，也不是医疗决策层。

### 5.2 推荐架构

```text
Local Health Warehouse
        ↓
Health Query API
        ↓
Health Context Builder
        ↓
OpenClaw health-assistant agent
        ↓
Insight Store / Report UI / User Feedback
```

事件链路采用轻事件模式：

```text
Local Health Warehouse event_outbox
        ↓
health.daily.updated / health.workout.created / health.sleep.updated
        ↓
OpenClaw 拉取受控 context
        ↓
生成 insight 或 report draft
```

原则上不把原始健康样本直接推给 OpenClaw。仓库只通知“发生了什么变化”，OpenClaw 再按权限拉取必要上下文。

### 5.3 Agent 形态

MVP 只设一个专用 agent：

```text
health-assistant
```

它覆盖：

```text
日报
周报
趋势问答
运动复盘
睡眠复盘
低风险生活方式建议
```

暂不拆分多个 agent。后续如果能力复杂，再拆为：

```text
health-insight agent
coach agent
report agent
safety-review agent
```

第一版保持单 agent，有利于权限边界和产品体验收敛。

### 5.4 Skill 与工具策略

第一版只允许自研健康 skill：

```text
local-health-warehouse skill
```

允许的工具：

```text
health_query
health_report_draft
health_feedback
health_event_pull
```

默认禁止的能力：

```text
shell / exec
arbitrary file read
arbitrary file write
browser
web search / web fetch
email / calendar / messaging
third-party health skill
third-party plugin
raw database access
```

如果未来需要消息提醒、日历计划或外部系统联动，必须通过单独 agent 和单独确认流程实现，不能复用 health-assistant 的健康数据上下文。

### 5.5 Context 策略

OpenClaw 默认只能读取最小化、聚合后的上下文。

默认允许：

```text
daily summary
weekly summary
metric trend
baseline comparison
sleep report
workout summary
已生成 insight
用户明确输入的问题与偏好
```

默认禁止：

```text
全量 raw samples
临床记录
药物与检验报告
定位数据
身份证明信息
通讯录或第三方联系人信息
数据库文件路径
密钥或 token
```

单次查询必须有明确范围：

```text
metric scope
date range
granularity
purpose
request_id
```

### 5.6 输出边界

允许输出：

```text
趋势解释
日报 / 周报
运动复盘
睡眠复盘
个人 baseline 对比
低风险生活方式建议
需要继续观察的信号
就医沟通材料整理
```

禁止输出：

```text
疾病诊断
用药建议
治疗方案
紧急医疗判断
确定性医学结论
自动联系医生 / 家人 / 第三方
把健康数据自动发送到外部服务
```

对于高风险问题，输出应转为：

```text
说明无法替代医生
建议寻求专业医疗意见
整理用户可带给医生的信息
提醒紧急症状应联系当地急救服务
```

### 5.7 Insight 持久化

AI 生成内容必须和健康事实分离保存。

每条 insight 至少记录：

```text
insight_id
created_at
source_agent
model_profile
query_scope
data_window
used_summary_version
confidence_level
user_feedback
```

Insight 不反写健康事实，不作为下一次分析的事实依据。用户可以把 insight 标记为：

```text
有帮助
不准确
太敏感
不想再看到此类建议
```

### 5.8 模型与隐私模式

MVP 默认不把健康上下文发送给外部模型。

第一版支持两种模式：

```text
Local mode:
- 本地模型或本地 OpenClaw runtime
- 默认推荐
- 只在本机处理健康上下文

Explicit cloud mode:
- 用户显式开启
- 显示将发送的数据范围
- 只发送最小化、聚合后的上下文
- 不发送 raw samples、数据库文件、密钥或身份信息
```

这条是产品信任边界，不在 MVP 中默认放开。

### 5.9 审计与控制

所有 OpenClaw 健康相关调用都必须进入 audit_log。

审计至少包含：

```text
request_id
agent_id
tool_name
query_scope
date_range
result_type
created_at
user_visible_action
```

第一版不保存完整模型思考过程，只保存可审计摘要、输入范围和输出结果。

### 5.10 第 3 阶段已确认决策

| 编号 | 决策 | 结果 |
|---|---|---|
| 3.1 | 智能层定位 | OpenClaw 是智能解释层，不是数据底座或医疗决策层 |
| 3.2 | Agent 策略 | MVP 只设一个专用 health-assistant agent |
| 3.3 | 事件模式 | 仓库发轻事件，OpenClaw 按权限拉取 context，不推 raw data |
| 3.4 | Skill / 工具 | 只用自研 local-health-warehouse skill 和专用只读工具 |
| 3.5 | Context 范围 | 默认只给聚合、最小化、带范围的健康上下文 |
| 3.6 | 模型隐私 | 默认不向外部模型发送健康上下文；cloud mode 需显式开启 |
| 3.7 | 输出边界 | 只做 wellness / self-management，不做诊断、用药、紧急判断 |
| 3.8 | 审计控制 | 所有健康 tool 调用和 insight 生成进入 audit_log；禁止自动分享 |

---


## 6. 第 4 阶段：健康洞察产品体验

状态：Confirmed，已确认

### 6.1 本阶段目标

第 4 阶段定义用户实际感知到的产品价值。

本产品第一版不做“复杂健康仪表盘”，而是做 insight-first 的个人健康助理：把 Apple Health 中分散的数据，转化为用户能理解、能追溯、能采取低风险行动的健康洞察。

它负责：

```text
生成今日简报、每周回顾、运动复盘和睡眠复盘
解释睡眠、活动、心率趋势和个人 baseline 的变化
回答用户关于自身趋势的问题
给出低风险、非诊断的生活方式建议
把用户反馈沉淀为后续洞察偏好
```

它不负责：

```text
复杂医学仪表盘
单一健康总分
疾病风险预测
实时健康告警
营养 / 减重 / 训练处方
社交分享或排行榜
医生端协作
```

核心原则：

> 第一版让用户更理解自己的趋势，而不是让用户被更多健康数字淹没。

### 6.2 产品入口

MVP 采用三类入口：

```text
iOS App:
- Apple Health 授权
- 同步状态
- 本地仓库连接状态
- 轻量提示：报告已生成 / 需要重新授权

Mac 本地界面:
- 今日简报
- 每周回顾
- Insight Inbox
- 设置、权限、审计、数据导出 / 删除

OpenClaw health-assistant:
- 自然语言问答
- 趋势解释
- 报告生成
- 用户反馈收集
```

iOS App 不承担完整健康分析体验。第一版的主体验在 Mac 本地界面和 OpenClaw health-assistant。

### 6.3 MVP 功能模块

第一版只做 5 个核心模块：

```text
Today Brief：今日 / 昨日健康简报
Weekly Review：每周健康回顾
Workout Review：运动复盘
Sleep Review：睡眠复盘
Trend Q&A：用户对自身趋势提问
```

再配一个基础承载面：

```text
Insight Inbox：保存、查看、反馈和归档所有洞察
```

暂缓模块：

```text
全局健康分
连续打卡游戏化
社交分享
营养与饮食计划
减重计划
疾病风险评分
医疗报告解读
医生协作
家庭成员共享
```

### 6.4 Insight 卡片结构

每条洞察采用固定结构，避免 AI 输出过度发散：

```text
标题：一句话说明主题
观察：实际发生了什么变化
证据：使用了哪些指标和时间范围
解释：可能原因，必须保持不确定性
建议：低风险下一步行动
信心：高 / 中 / 低，或提示数据不足
反馈：有帮助 / 不准确 / 太敏感 / 不再显示
```

示例结构：

```text
标题：过去一周入睡时间更晚
观察：你的平均入睡时间比前 4 周晚了约 45 分钟
证据：使用最近 7 天睡眠区间与 28 天 baseline 对比
解释：可能与晚间运动、工作节奏或作息变化有关
建议：今晚可以优先尝试固定上床时间，而不是增加训练量
信心：中等，因最近 2 天睡眠数据有延迟补全
```

注意：示例只是表达形式，不作为固定医学规则。

### 6.5 洞察类型

MVP 支持四类洞察：

```text
描述型：告诉用户发生了什么变化
解释型：解释这种变化可能意味着什么
行动型：给出低风险、可撤回的生活方式建议
整理型：把近期趋势整理成用户可带给医生或教练看的材料
```

MVP 不支持：

```text
诊断型洞察
用药型洞察
紧急分诊型洞察
疾病风险预测型洞察
确定性因果判断
```

### 6.6 触发策略

第一版采用低打扰策略。

默认触发：

```text
早晨：睡眠数据稳定后生成 Sleep Review / Today Brief
晚上：生成当天活动与恢复简报
运动后：生成 Workout Review
每周固定时间：生成 Weekly Review
用户提问时：生成按需趋势解释
```

事件必须节流：

```text
同一天多次同步合并处理
心率、步数等高频数据不直接触发多条洞察
睡眠数据允许延迟补全后再更新
不做实时健康警报
```

通知策略：

```text
默认 inbox-first，不主动推送健康判断
可选开启“报告已生成”类本地提醒
不推送惊吓式、诊断式或紧急式健康通知
```

### 6.7 语气与安全边界

输出语气必须满足：

```text
非诊断
非恐吓
基于个人 baseline
明确数据范围
明确不确定性
优先建议低风险行为
遇到高风险症状时建议寻求专业帮助
```

推荐表达结构：

```text
你最近的数据出现了什么变化
这个变化可能与什么有关
目前数据是否足够支持判断
你可以尝试什么低风险调整
什么情况下应该咨询专业人士
```

禁止表达：

```text
“你患有……”
“这说明你一定……”
“你必须立即……”
“根据数据可以诊断……”
“我建议你服用……”
```

### 6.8 个性化策略

第一版只做轻量个性化。

允许用户设置：

```text
主要关注目标：睡眠 / 活动 / 运动恢复 / 体重趋势
作息偏好
运动类型偏好
报告频率
不想看到的洞察类型
```

不做：

```text
基于敏感信息自动推断疾病或心理状态
把用户目标转化为强制训练 / 饮食处方
根据一次异常生成长期结论
```

用户反馈只影响后续洞察排序和表达风格，不反写健康事实。

### 6.9 数据充分性与评分策略

第一版不做全局健康分。

原因：单一健康分容易给用户造成过度确定感，也容易把运动、睡眠、心率等不同维度错误合并成一个看似精确的结论。

第一版采用：

```text
趋势变化
个人 baseline 对比
数据充分性提示
信心等级
维度化状态标签
```

允许的标签：

```text
活动较平稳
睡眠规律性下降
恢复信号偏弱
训练量较上周增加
数据不足，暂不判断
```

暂不采用：

```text
健康总分
疾病风险分
寿命预测
恢复处方分
医疗风险等级
```

### 6.10 用户反馈闭环

Insight Inbox 支持用户对每条洞察反馈：

```text
有帮助
不准确
太敏感
不相关
不再显示类似内容
```

反馈进入 Insight Store，用于：

```text
调整后续洞察优先级
减少重复或用户不喜欢的主题
标记低质量洞察样本
帮助用户建立自己的健康偏好
```

反馈不用于：

```text
修改健康事实
自动诊断
自动训练外部模型
自动分享给第三方
```

### 6.11 第 4 阶段已确认决策

| 编号 | 决策 | 结果 |
|---|---|---|
| 4.1 | 产品体验定位 | Insight-first，不做复杂健康仪表盘 |
| 4.2 | 产品入口 | iOS 负责授权 / 同步，Mac 本地界面 + OpenClaw 负责洞察体验 |
| 4.3 | MVP 模块 | Today Brief、Weekly Review、Workout Review、Sleep Review、Trend Q&A、Insight Inbox |
| 4.4 | 洞察结构 | 每条 insight 固定包含观察、证据、解释、建议、信心和反馈 |
| 4.5 | 通知策略 | Inbox-first，默认不推送健康判断；只允许可选的“报告已生成”提醒 |
| 4.6 | 评分策略 | 第一版不做全局健康分，只做趋势、baseline、信心等级和维度标签 |
| 4.7 | 个性化 | 只做目标、偏好和报告频率；不自动推断疾病或心理状态 |
| 4.8 | 安全语气 | 非诊断、非恐吓、基于 baseline，遇到高风险症状建议寻求专业帮助 |

---


## 7. 第 5 阶段：隐私、安全、合规与审核边界

状态：Confirmed，已确认

### 7.1 本阶段目标

第 5 阶段不是写法律意见，而是确定生产级产品在隐私、安全、审核和用户控制上的默认边界。

本阶段负责：

```text
明确健康数据的使用目的和禁止用途
定义授权、撤销、删除、导出和审计能力
定义本地仓库、同步通道和 OpenClaw 的安全边界
定义外部模型、第三方 SDK、App Store 审核的进入条件
把医疗、研究、儿童、保险、雇主等高合规场景排除出 MVP
```

本阶段不负责：

```text
制定各国家 / 地区的完整法律合规方案
设计医院 / 医生端工作流
设计保险、雇主福利或研究项目
设计云端账号体系
设计备份 / 恢复能力
```

核心原则：

> 隐私不是后置合规模块，而是产品默认行为：本地优先、最小采集、最小暴露、明确控制、可审计。

### 7.2 数据用途边界

MVP 只允许健康数据用于用户直接受益的个人健康管理：

```text
趋势分析
日报 / 周报
睡眠、活动、运动和心率趋势解释
个人 baseline 对比
低风险生活方式建议
用户主动发起的健康趋势问答
```

MVP 禁止：

```text
广告定向
营销画像
数据经纪
向第三方出售或交换数据
保险 / 雇主福利评分
基于健康数据的动态定价
训练外部模型
未经用户明确同意的第三方 AI 处理
```

这条边界应写入产品说明、隐私政策、App Review notes 和内部开发规范。

### 7.3 用户控制能力

第一版必须提供这些控制项：

```text
查看 Apple Health 授权状态
暂停 iOS 同步
重新同步
断开本地仓库连接
删除本地健康仓库
导出用户可读的数据副本
查看最近的健康数据查询与 insight 生成记录
```

需要明确区分：

```text
数据导出：用于用户控制权和可携带性
备份 / 恢复：MVP 暂不做
```

因此第 2 阶段的“暂不做备份”保持不变。

### 7.4 本地安全边界

MVP 安全边界采用保守配置：

```text
SQLite / SQLCipher 加密本地健康仓库
密钥引用存放在系统 Keychain / 安全存储中
iPhone 与本地仓库必须完成设备配对
移动端上传使用 device id + timestamp + HMAC / token
本地 API 默认只监听本机 / 私有网络
公网暴露默认禁止
高风险操作需要二次确认
```

网络策略：

```text
本地局域网：可用于开发和早期 MVP
Tailscale / WireGuard：推荐作为长期远程访问方式
公网 HTTPS：不进入 MVP 默认路径
```

### 7.5 OpenClaw 与模型隐私

默认模式：

```text
OpenClaw 只能调用 Health Query API
默认只使用聚合上下文
默认不向外部模型发送健康上下文
默认不允许第三方 skill / plugin 处理健康数据
默认不允许自动分享、自动发消息或自动上传报告
```

可选 cloud mode 必须满足：

```text
用户显式开启
说明会发送哪些健康上下文
上下文最小化
按会话或按功能授权
允许随时关闭
相关调用进入 audit_log
```

cloud mode 不作为 MVP 的默认体验。

### 7.6 App Store 审核准备

iOS 采集 App 的审核材料应包括：

```text
隐私政策 URL
HealthKit 使用目的说明
每类健康数据的用途说明
App Privacy 信息
第三方 SDK 清单
Privacy Manifest / required reason API 检查
App Review notes：说明本产品本地优先、不做诊断、不做广告、不写 HealthKit、不存储健康信息到 iCloud
测试账号或本地测试说明，如审核需要
```

产品文案需要避免：

```text
诊断疾病
治疗疾病
紧急健康监控
医学风险预测
医生级判断
保证改善健康结果
```

### 7.7 暂不进入的高合规场景

MVP 不进入以下场景：

```text
健康研究 / 人体研究
临床记录 / FHIR 分析
医生协作或远程医疗
儿童或家庭监护
保险、雇主福利、风控评分
紧急告警或跌倒 / 心脏事件监控
处方、用药或治疗建议
跨用户数据比较或排行榜
```

这些能力以后如果要做，必须作为独立阶段重新决策。

### 7.8 审计与安全事件处理

所有敏感动作都需要进入审计日志：

```text
OpenClaw 健康查询
insight 生成
数据导出
本地仓库删除
cloud mode 开启 / 关闭
权限变化
高风险工具被拦截
```

审计日志用于：

```text
让用户知道数据何时被使用
排查错误洞察
复盘安全问题
限制 OpenClaw 工具越权
支持未来合规检查
```

审计日志不应该成为新的隐私风险，因此默认只保留必要元数据，不重复保存大量原始健康数据。

### 7.9 第 5 阶段已确认决策

| 编号 | 决策 | 结果 |
|---|---|---|
| 5.1 | 隐私姿态 | Local-first，默认不联网、不云同步、不外发健康上下文 |
| 5.2 | 数据用途 | 只用于用户直接受益的健康管理，不用于广告、营销、数据经纪或画像 |
| 5.3 | 用户控制 | 提供授权状态、暂停同步、撤销、删除、导出和审计查看；备份仍不在 MVP 内 |
| 5.4 | 本地安全 | 加密数据库、Keychain 密钥引用、设备配对、HMAC / token、本地网络或 Tailscale |
| 5.5 | 模型隐私 | 默认本地上下文；cloud mode 必须显式开启并最小化上下文 |
| 5.6 | 审核准备 | 准备隐私政策、HealthKit 用途说明、App Privacy、SDK / Privacy Manifest 检查 |
| 5.7 | 高合规排除 | MVP 不做健康研究、临床记录、儿童场景、紧急告警、医生协作或保险 / 雇主场景 |
| 5.8 | 审计控制 | 健康查询、insight、导出、删除、cloud mode 均进入审计，并需要清晰用户动作 |

---


## 8. 第 6 阶段：生产工程与发布架构

状态：Confirmed，已确认

### 8.1 本阶段目标

第 6 阶段的目标是把已确认的产品边界转成可开发、可测试、可发布、可诊断的工程方案。

本阶段负责：

```text
定义 MVP 的发布单元
定义 iOS、health-server、OpenClaw health package 的职责边界
确定数据链路与事件链路的生产化方式
定义数据质量、测试、审计和发布门槛
定义本地部署、诊断、日志和升级策略
```

本阶段不负责：

```text
设计云端 SaaS 架构
设计多用户账号体系
设计 Redis / NATS / MQTT 等平台化事件总线
设计备份 / 恢复能力
设计医生端、保险端、雇主端或研究平台
```

核心原则：

> 先做可验证、可限制、可诊断的本地产品，而不是一开始做平台化系统。

### 8.2 MVP 发布单元

MVP 拆成三个主要发布单元：

```text
iOS HealthBridge App:
- HealthKit 授权
- HealthKit 只读采集
- iPhone 本地 Outbox
- 与 Mac / 本地主机配对
- 上传同步
- 同步状态与用户控制

health-server:
- Ingestion API
- 数据校验与规范化
- SQLite / SQLCipher 本地仓库
- daily / weekly summary builder
- baseline builder
- event_outbox
- OpenClaw Context API
- 本地诊断与审计接口

OpenClaw health package:
- health-assistant agent
- local-health-warehouse skill
- 只读 health tools
- webhook receiver 或 event pull worker
- Today Brief / Weekly Review / Insight 生成
```

第一版不单独做云端 backend，也不把 iOS App 做成完整健康主应用。

### 8.3 数据链路与事件链路

生产架构延续已确认的职责拆分：

```text
数据链路：iOS App → health-server → 本地健康仓库
事件链路：health-server → event_outbox → OpenClaw
```

MVP 采用：

```text
Webhook + Outbox
OpenClaw 按权限拉取 context
文件报告输出作为辅助能力
```

暂不采用：

```text
Redis / NATS / MQTT event bus
OpenClaw 直接读 DB
server 直接把 raw data 推给 OpenClaw
server 高频触发 OpenClaw 大分析
```

当 webhook 失败时，事件保留在 `event_outbox` 中；OpenClaw 可以通过事件拉取接口补处理。这样既保留响应速度，也避免 OpenClaw 未启动时丢事件。

### 8.4 数据质量门槛

生产版必须把数据质量放在 insight 之前。

进入 summary / insight 前，数据至少经过：

```text
batch id 幂等检查
HealthKit sample 唯一键去重
单位标准化
时区标准化
source / device 保留
删除事件 tombstone 处理
日汇总可重建
baseline 生成窗口可追溯
```

每条 insight 必须知道：

```text
使用了哪个时间范围
依赖了哪些 summary / baseline
数据是否完整
是否存在延迟更新或部分授权
是否存在低置信度原因
```

睡眠、workout、心率这类容易延迟补全的数据，需要 debounce 和定时修复任务，而不是一有变化就立即生成最终结论。

### 8.5 测试策略

第一版测试不追求医学正确性，而追求数据链路可靠、权限边界可靠、输出边界可靠。

MVP 测试集包括：

```text
HealthKit fixture / simulator 测试
移动端 Outbox 重试测试
iOS → health-server ingest contract 测试
数据库 migration 测试
summary / baseline golden tests
删除 / 更新 / 重复样本测试
OpenClaw health tool contract 测试
insight 输出边界测试
隐私与安全回归测试
端到端 happy path 测试
```

端到端 happy path 至少覆盖：

```text
连接 Apple Health
授权核心数据
iOS 采集并上传
health-server 入库并聚合
event_outbox 生成事件
OpenClaw 拉取 context
生成 Today Brief
audit_log 记录查询和 insight
用户查看同步状态与审计记录
```

### 8.6 本地诊断与可观测性

MVP 必须有本地诊断面板，而不是只靠日志排查。

诊断面板至少显示：

```text
iOS 最后同步时间
本地仓库状态
ingest batch 成功 / 失败数量
event_outbox backlog
summary builder 最近运行时间
OpenClaw 连接状态
最近 insight 生成状态
最近高风险操作审计记录
数据库 schema version
```

日志策略：

```text
系统日志不保存原始健康 payload
错误日志默认脱敏
审计日志只保存必要元数据
默认不上传外部 telemetry
可选 crash log 必须剥离健康数据
```

### 8.7 发布与部署路径

第一版按三步发布：

```text
Internal Alpha:
- 单用户、单 iPhone、单 Mac
- 本地局域网
- 手动配置
- 固定 fixture 和真实小样本验证

Private Beta:
- TestFlight iOS App
- Mac 本地 health-server
- LAN / Tailscale
- OpenClaw health package allowlist
- 本地诊断面板

Limited MVP:
- 完整 onboarding
- 隐私政策和 App Review 材料齐备
- 安装 / 卸载 / 删除本地数据路径明确
- 高风险能力默认关闭
```

Mac 侧部署策略：

```text
技术预览：Docker Compose 可接受
更接近产品：签名的 Mac helper / 本地服务
长期：NAS / home server 作为独立路线
```

### 8.8 发布前红线

以下条件未满足，不进入公开发布：

```text
不能确认 HealthKit 权限文案
不能确认本地删除路径
不能确认 OpenClaw tool allowlist
不能确认 cloud mode 默认关闭
不能确认健康数据不进入外部 telemetry
不能确认 insight 不做诊断、用药或紧急判断
不能确认 raw data 不被推给 OpenClaw
不能确认日志与报告不泄露过多敏感数据
```

### 8.9 后续平台化路径

以下能力都放到 MVP 之后，单独决策：

```text
Redis / NATS / MQTT event bus
多 agent 消费模型
NAS / home server 安装包
加密备份 / 恢复
cloud mode
跨设备同步
家庭版 / 多用户
第三方数据源
临床记录或医生协作
```

### 8.10 第 6 阶段已确认决策

| 编号 | 决策 | 推荐 |
|---|---|---|
| 6.1 | 发布单元 | MVP 拆为 iOS HealthBridge App、Mac health-server、OpenClaw health package |
| 6.2 | 集成方式 | 采用 Webhook + Outbox + OpenClaw 拉取 context，不在 MVP 引入 Redis / NATS |
| 6.3 | 部署路径 | Internal Alpha 用 LAN，Private Beta 用 LAN / Tailscale，Mac 侧先支持 Docker Compose / 本地服务 |
| 6.4 | 数据质量门槛 | 幂等、去重、单位 / 时区标准化、删除 tombstone、summary 可重建、insight 可追溯 |
| 6.5 | 测试策略 | fixture、contract、migration、aggregation、OpenClaw tool、隐私安全、端到端测试必须进入发布门槛 |
| 6.6 | 可观测性 | 提供本地诊断面板和审计日志；默认不上传外部 telemetry 或健康 payload |
| 6.7 | 发布节奏 | Internal Alpha → Private Beta → Limited MVP；公开 App Store 发布放在隐私和审核材料稳定之后 |
| 6.8 | 后续能力 | Event Bus、NAS、备份 / 恢复、cloud mode、多用户均作为 MVP 后独立阶段决策 |


---

## 9. 外部约束记录

本方案已纳入以下约束：

1. Apple HealthKit 访问必须基于用户授权，且读取 / 写入权限分开。
2. HealthKit 数据不能用于广告、营销或数据经纪用途。
3. 第一版不接入临床记录，避免过早进入高敏感合规范围。
4. OpenClaw 智能层必须通过专用 skill 和只读 API 访问健康数据，不能无边界接触原始仓库。
5. OpenClaw 的 tools、skills、plugins 是不同能力面：健康产品只使用受控工具和自研 skill，不开放第三方插件面。
6. OpenClaw 官方安全建议包含 sandbox、严格 tool allowlist、密钥不进入 prompt；健康 agent 必须采用这些边界。
7. 第三方 skill / plugin 生态存在供应链与权限扩大风险，MVP 不使用第三方健康 skill。
8. App Store 上架需要准备准确的 App Privacy 信息和隐私政策，并保持与实际数据实践一致。
9. 第三方 SDK、Privacy Manifest、required reason API、签名要求需要在提交前进入审核清单。
10. 若未来启用第三方 AI 或云端模型，必须在产品内明确披露健康上下文的发送范围并取得显式许可。

参考来源：

- Apple HealthKit Authorization: https://developer.apple.com/documentation/healthkit/authorizing-access-to-health-data
- Apple HealthKit Samples: https://developer.apple.com/documentation/healthkit/samples
- Apple App Store Review Guidelines: https://developer.apple.com/app-store/review/guidelines/
- Apple App Privacy Details: https://developer.apple.com/app-store/app-privacy-details/
- Apple App Store Connect Manage App Privacy: https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/
- Apple Privacy Requirement for App Submissions: https://developer.apple.com/news/?id=pvszzano
- OpenClaw: https://github.com/openclaw/openclaw
- OpenClaw sandboxing: https://docs.openclaw.ai/gateway/sandboxing
- OpenClaw capabilities overview: https://docs.openclaw.ai/tools
- OpenClaw skills: https://docs.openclaw.ai/tools/skills
- OpenClaw security: https://docs.openclaw.ai/gateway/security
- OpenClaw GitHub: https://github.com/openclaw/openclaw
- Third-party skill ecosystem risk reference: https://www.theverge.com/news/874011/openclaw-ai-skill-clawhub-extensions-security-nightmare


---

## 10. 本轮冻结说明

用户已确认第 6 阶段 8 条生产工程与发布架构决策，并明确本轮不进入第 7 阶段“商业化、路线图与 MVP 范围冻结”。

因此，后续 Codex 实现任务只覆盖第一个 MVP 的工程落地：iOS HealthBridge App、Mac health-server、OpenClaw health package、测试、诊断和 Internal Alpha / Private Beta / Limited MVP 交付准备。

以下内容不在当前实现范围内：商业化、定价、增长、公开 App Store 发布策略、家庭版、多用户、云端 SaaS、备份 / 恢复、Event Bus、NAS 路线、临床记录、医生协作、保险 / 雇主场景。
