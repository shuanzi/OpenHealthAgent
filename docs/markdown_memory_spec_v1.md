# 本机 Markdown 个人健康记忆规范 v1

`oha-memory-md-v1` 落实 [ADR 0010 的 D3 决定](/docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md)。本文给出文件格式、治理流程和可复制模板。接口授权见[智能洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md)。

## 1. 定位与核心原则

OpenHealthAgent 的家庭健康数据仓库（SQLCipher）存储高频、客观、确定性的生理事实与归档简报；而人的生活语境（出差、备赛、伤病康复、沟通偏好、短期主观压力）具有高度主观性、低频变更和需要随时可读可改的特征。依据机主决策 **D3**，个人主观记忆**不进入 SQLCipher**，而是以本机明文 Markdown 文档作为唯一事实源，交由机主与外部 Personal Agent 共同维护。

本机制严格遵循以下 5 项原则：

1. **Mac 本机明文 Markdown 单一事实源**：Mac 为机主个人私有物理设备，直接以标准 UTF-8 Markdown 文件存储。`health-server` 与 Mac App 每次实时读盘计算哈希，**绝不在 SQLCipher 中建立记忆表或二级缓存**，彻底消除多端双写漂移。
2. **家庭成员物理目录隔离**：严格按照 `family_members.slug`（遵循[家庭仓库契约](/contracts/family_warehouse_and_agent_v1.md)：1–32 个小写字母、数字或连字符，以字母或数字起止）分目录隔离，活跃文件的 Frontmatter 还绑定不可变 `member_id`，与授权成员不符时拒绝读写。
3. **人机共读与手写保留**：文件既可由外部 Agent 通过受控接口增量读写，也可由机主随时使用 Obsidian、Typora、VS Code 或任意编辑器直接修改。服务端结构化读写逻辑**严格保留用户手写的无 ID 自由段落与备注原样不动**。
4. **防 LLM 整文件覆写丢记忆**：外部 Agent 严禁通过“全量重写文件”的方式更新记忆；标准写通道仅提供按 `(doc_type, section, entry_id?)` 精准增量 patch 的能力，并强制校验 `expected_etag` 乐观锁，彻底杜绝大模型因上下文截断或注意力漂移抹除历史长期记忆。
5. **防过期上下文长期污染**：短期生活状态强制绑定过期日期（TTL），过期条目默认不进入日常简报上下文，并通过周期性 Compaction 迁入按月归档文件，保持 `active_context.md` 始终轻巧鲜活。

---

## 2. 目录结构、配置项与文件职责边界

### 2.1 `owner.json` 配置项（`MacConfig`）

家庭配置（`profile == "relay-mac-family-personal"`）的 `owner.json` 接受可选字段 `memory_root`。

```json
{
  "memory_root": "~/Library/Application Support/OpenHealthAgent/memory"
}
```

- **缺省行为**：当 `owner.json` 省略 `memory_root` 或设为 `null` 时，默认解析为 `~/Library/Application Support/OpenHealthAgent/memory`。
- **自定义路径**：机主可将该字段指向本机 Obsidian Vault 子目录或仅本地托管的 Git 目录。支持 `~` 展开及绝对路径。其他 profile 沿用原配置校验。
- **初始化行为**：守护进程在家庭模式启动且首次读写记忆时自动确保 `<memory_root>/`、`<memory_root>/MEMORY_SPEC.md` 及各活跃成员目录存在；非主成员删除最终完成后，将 `profile.md`、`active_context.md`、`changelog.md` 和 `archive/YYYY-MM.md` 移入 `<memory_root>/.deleted/<slug>-<member_id 前八位>/`，保留机主另建文件。删除记录永久保留 slug，阻止分配给新成员。

### 2.2 物理目录树与文件职责

```text
<memory_root>/
├── MEMORY_SPEC.md                 # 简明读写规范（供本机/外部任意 Agent 开箱即查）
└── <member_slug>/                 # 按 family_members.slug 严格隔离（如 owner/）
    ├── profile.md                 # 【长期稳定画像】目标、作息基线、沟通偏好、长期约束
    ├── active_context.md          # 【短期活跃上下文】近期日程、体感压力与待确认提议（强制 TTL）
    ├── changelog.md               # 【变更审计流】只追加（append-only）的精简操作流水
    └── archive/
        └── YYYY-MM.md             # 【过期与归档库】按月归档的过期短期条目与停用长期条目
```

| 文件路径 | 职责边界 | 简报加载策略 | 容量软建议 / 硬上限 |
| :--- | :--- | :--- | :--- |
| `MEMORY_SPEC.md` | 供外部或本机 Agent 查阅的自包含精简操作规约 | 初次接入或异常自查时按需读取 | 建议 `≤ 8 KB` |
| `<slug>/profile.md` | 长期稳定的个人健康语境与教练协作偏好 | **每次晨昏简报 / 对话必读** | 建议 `≤ 80 条` / **硬上限 `16 KB`** |
| `<slug>/active_context.md` | 短期事件（出差/备赛）、近期主观体感、待确认长期提议 | **必读（仅加载未过期条目）** | 建议 `≤ 30 条` / **硬上限 `12 KB`** |
| `<slug>/changelog.md` | 记录记忆新增、修改、转正与归档的只追加单行日志 | **简报默认不加载**（审计与回溯用） | 按月/年可轮转，单行 `≤ 256 B` |
| `<slug>/archive/YYYY-MM.md` | 已过期或手动归档的历史条目仓库 | **简报默认不加载**（历史回顾按需检索） | 无硬上限（按自然月切分） |

---

## 3. YAML Frontmatter 与条目语法规范

### 3.1 YAML Frontmatter（`profile.md` 与 `active_context.md` 必填）

两个活跃文件顶部必须包含标准 YAML Frontmatter：

```yaml
---
schema_version: "oha-memory-md-v1"
member_slug: "owner"
member_id: "84919e7b-2941-4210-90f8-3a9a8eab5324"
doc_type: "profile"            # 仅允许: profile | active_context
revision: 12                   # 每次服务端增量写入自动 +1 的单调整数
updated_at: "2026-12-04T08:15:00+08:00"
updated_by: "agent:openclaw"   # 约定格式: agent:<label> | mac-ui | manual-edit
---
```

- 守护进程初始化时写入 `member_id`，已有文件缺少该字段时在下次受控修改该文件时补齐。机主编辑时保留其原值。
- 除 `doc_type` 外，`changelog.md` 与 `archive/YYYY-MM.md` 可选轻量 Frontmatter 或直接以标准一级标题开头。
- 日期按该成员的本地时区解释。短期条目在过期日当天仍有效，到下一天才排除；`profile.md` 的日期用于复核。机主通过编辑器修改文件时可以保留原有 `revision`，服务端仍按两个活跃文件的完整字节重算下文定义的复合 `etag`，并在下次写入时自动同步递增 `revision` 与更新 `updated_at`。

### 3.2 标准分区结构（Exact Headings）

#### `profile.md` 5 大标准分区
1. `## 目标（Goals）` —— 阶段性健康、睡眠、有氧/力量或长寿维度聚焦方向。
2. `## 运动与作息画像（Lifestyle & Baseline）` —— 运动习惯、日常排班、饮食/咖啡因规律、常规睡眠作息。
3. `## 沟通与教练偏好（Preferences）` —— 回复篇幅、语气风格、是否反感催练、简报偏好时段。
4. `## 生理情境与非临床背景（Health Context）` —— 仅限非临床自述（如既往膝伤约束、经期/孕期/围绝经期情境开关、长辈日常行动关注点）。
5. `## 长期约束与防线（Guardrails）` —— 长期不可逾越的作息/运动限制、红线与明确“不要做什么”的指示。

#### `active_context.md` 3 大标准分区
1. `## 近期日程与环境变化（Events）` —— 出差、跨时区倒时差、赛前减量、高压考试/工作周、短暂生病休整期。
2. `## 近期主观体感与压力（Mood & Energy）` —— 用户自述的近期疲惫感、肌肉酸痛、情绪压力或睡眠主观体验。
3. `## 待确认记忆提议（Proposed Updates）` —— Agent 从近期对话中提炼出、尚未经机主确认是否升格进 `profile.md` 的候选长期条目。

### 3.3 单行结构化条目格式

为兼顾人类在 Obsidian/编辑器中直观阅读与服务端按 ID 精准 patch，所有结构化条目采用**单行 Markdown 列表语法**（禁止在单条内部换行）：

```markdown
- `[mem_20261204_01]` **出差北京，晚间应酬偏多** | 生效: 2026-12-04 | 过期: 2026-12-07 | 状态: confirmed | 来源: agent:chat
```

字段精确约束如下：

| 字段位置 | 格式与约束 | 说明 |
| :--- | :--- | :--- |
| `entry_id` | `` `[mem_YYYYMMDD_NN]` `` | 服务端自动分配（格式 `mem_` + 8 位本地日期 + `_` + 2 位及以上递增序号，如 `mem_20261204_01`）。手动新增行若无 ID，服务端读取时视作自由手写段落保留。 |
| 核心事实 | `**文本**`（1–160 字符） | 简洁陈述核心事实，禁止包含换行符 `\n`、管道符 `\|`（写入时自动转义或替换为全角/斜杠）及敏感临床诊断词。 |
| `生效` | `生效: YYYY-MM-DD` | 合法日历日期；默认当天。 |
| `过期` | `过期: YYYY-MM-DD` 或 `过期: 长期` | `active_context.md` **必须填写 `YYYY-MM-DD` 具体过期日**（`proposed` 条目默认给 14 天待确认 TTL）；`profile.md` 可写 `长期` 或具体复核日期 `YYYY-MM-DD`。 |
| `状态` | `confirmed` \| `proposed` | `profile.md` 仅允许 `confirmed`；`active_context.md` 的「待确认记忆提议」分区使用 `proposed`，其余两分区使用 `confirmed`。 |
| `来源` | `agent:<label>` \| `mac-ui` \| `manual-edit` | 标识最后写入方（`<label>` 取字母/数字/连字符/下划线）。 |

### 3.4 与自由手写段落共存时的严格保留规则

机主在 `profile.md` 或 `active_context.md` 的任意分区下可能自行书写背景说明、Markdown 列表（无 `` `[mem_...]` `` 前缀）、引用块或空行。服务端结构化编辑引擎必须遵守以下解析与写回规则：

1. **按行无损扫描**：仅识别满足 `` ^-\s+`\[mem_[0-9]{8}_[0-9]{2,}\]`\s+ `` 前缀的行作为结构化记忆条目；其余标题、子标题、无 ID 列表项、普通段落与注释作为 `raw_user_block` 保留原始字节和顺序。
2. **原地更新，不重排文件**：更新已有 `entry_id` 时仅替换该单行；新增条目时追加到目标 `## 标准分区` 末尾（紧贴该分区最后一个结构化条目或分区末尾空行前），绝不重新排序或格式化其他分区。
3. **目标分区缺失时的安全补齐**：若用户手改误删了某个标准 `##` 标题，新增条目时在文件末尾自动补建该标准 `##` 标题后再追加，绝不覆盖已有正文。

---

## 4. 双通道读写协议与并发安全

### 4.1 通道 A：标准受控协议（`/agent/v1/memory/*` HTTP / MCP / CLI）

通道 A 是外部 Personal Agent（容器、远程受控节点或独立 CLI/MCP 客户端）访问记忆的**唯一推荐通道**。所有请求遵守[家庭仓库契约](/contracts/family_warehouse_and_agent_v1.md)的认证、Host/Origin 校验、成员 Token 单一绑定（拒绝 `member_id` 入参）与 `Cache-Control: no-store` 约束。

#### 独立权限作用域（Scopes）
在既有 `member_agent_tokens` 作用域体系上新增两项独立权限：
- `memory:read`：家庭 Token 的默认授权随 `read:l1` 授予此 scope。业务读取校验显式生效的 `memory:read`，写权限独立。
- `memory:write`：由机主独立开启。允许调用增量写入、归档、整理与受控提议解决端点，未授权返回 `403 forbidden`。

#### 端点与同源 MCP / CLI 工具映射

| HTTP 路由 | MCP 工具名 | `openhealth-cli` | 所需 Scope | 功能与输入/输出契约 |
| :--- | :--- | :--- | :--- | :--- |
| `GET /agent/v1/memory` | `get_member_memory` | `memory get` | `memory:read` | 可选参数 `include_expired`（默认 `false`）。返回 `{member_slug, etag, profile: {...}, active_context: {...}, expired_pending_count, freeform_notes_present, byte_sizes}`。默认过滤 `expires_at < today` 的短期条目，绝不默认返回 `changelog.md` 与 `archive/`。任一活跃文件头无法解析时返回 `422 {"error":"memory_format_corrupted"}`。 |
| `POST /agent/v1/memory/entries` | `upsert_memory_entry` | `memory upsert` | `memory:write` | 请求：`{doc_type, section, entry_id?, fact, valid_from?, expires_at?, status?, expected_etag}`。**强制必填 `expected_etag`**；传入 `entry_id` 为原地更新，省略则分配新 `[mem_YYYYMMDD_NN]` 并追加到目标分区。返回最新条目、`new_etag`、`revision` 与容量提示。 |
| `POST /agent/v1/memory/entries/{entry_id}/archive` | `archive_memory_entry` | `memory archive` | `memory:write` | 请求：`{reason?, expected_etag}`。从 `profile.md` 或 `active_context.md` 移除指定条目，追加至 `archive/YYYY-MM.md` 并记录 `changelog.md`。 |
| `POST /agent/v1/memory/compact` | `compact_member_memory` | `memory compact` | `memory:write` | 请求：`{expected_etag?}`。扫描 `active_context.md` 中所有 `expires_at < today` 的条目，批量迁入对应月份 `archive/YYYY-MM.md`，更新 Frontmatter 与 `changelog.md`，返回 `{archived_count, remaining_active_count, pending_proposals_count, new_etag}`。 |
| `POST /agent/v1/memory/proposals/{entry_id}/resolve` | `resolve_memory_proposal` | `memory resolve-proposal` | `memory:write` | 受控确认端点：请求 `{action: "accept" \| "dismiss", target_section?, expected_etag}`。`accept` 将 `proposed` 条目转为 `confirmed` 迁入 `profile.md` 指定分区；`dismiss` 迁入归档。**Agent 仅可在用户在对话中明确指令“同意/采纳/忽略”后调用**。 |

> **桌面端对应路由**：Mac App 控制塔通过 `GET /local/v2/memory`（`desktop_read`）实时读取磁盘内容，并通过 `POST /local/v2/memory/proposals/{entry_id}/resolve` 与 `POST /local/v2/memory/compact`（`desktop_admin`）直接代机主处理提议与整理。
> **核心铁律**：服务端**严禁提供**接收整篇 Markdown 文本并覆盖写回的 HTTP/MCP 接口。

#### 并发乐观锁与服务端安全写盘规范

1. **复合 `etag` 计算**：`GET /agent/v1/memory` 计算 `etag = sha256(bytes(profile.md) || b"\0" || bytes(active_context.md))` 的小写十六进制摘要（文件不存在视为空字节）。
2. **`409 Conflict` 乐观锁**：新增或更新条目、归档单条和处理提议均要求 `expected_etag`。批量整理允许省略，服务端在写入前重新读盘并以该次快照执行。凡提供 `expected_etag` 的 POST 请求，若服务端实时重算的磁盘文件 `etag` 与请求值不一致（例如机主刚在 Obsidian 编辑保存了文件，或另一 Agent 刚完成写入），立即拒绝写入并返回 `409 Conflict`（错误码 `{"error": "memory_etag_conflict", "current_etag": "..."}`）。调用方必须重新拉取 `get_member_memory`、基于最新文本做语义合并后再重发。
3. **路径安全校验（防目录穿越）**：服务端解析 `<memory_root>/<member_slug>/...` 后必须执行 `Path.resolve(strict=False)` 校验，确保目标文件路径严格位于对应成员子目录内，拒绝任何包含 `..`、空字节或跨成员符号链接（symlink）指向外部目录的写入请求。
4. **容量硬上限保护**：写入后若 `profile.md > 16384 字节` 或 `active_context.md > 12288 字节`，拒绝本次提交并返回 `400 memory_budget_exceeded`，提示先执行归档或精简。
5. **原子写盘与审计**：服务端按成员串行化修改和并发校验，每个文件的写盘遵循 `同目录创建 0600 临时文件 → 写入并 flush + os.fsync → 原子交换并比对实际替换出的旧文件 → 目录 fsync`；检测到编辑器刚保存时恢复其版本。若恢复时又有保存，则额外保留冲突副本并返回 409。每次写操作在 `changelog.md` 追加单行记录，并在 SQLCipher `audit_log` 中写入一条脱敏审计记录（仅记动作名、成员、Token ID 与结果，**绝不把记忆明文写入 SQLCipher `audit_log`**）。审计或提交失败时，服务端仅回退仍与本次发布字节相同的文件，并返回 503。较新的编辑保留在本机。

### 4.2 通道 B：本机直读直写兼容规则

当机主直接用 Obsidian / Typora / VS Code 编辑，或本机运行具备本机文件系统权限的本地 Agent（如本地终端助手）直接读取 `<memory_root>/<member_slug>/*.md` 时，遵循以下兼容约定：

1. **无缓存实时读盘**：`health-server` 与 Mac App 每次请求均实时读取磁盘文件计算 `etag`，机主手改保存后下一次简报查询或界面刷新读取已保存内容。直接编辑可能与受控写入相遇，此时按上述冲突规则处理。
2. **推荐优先走通道 A**：即使本地 Agent 拥有磁盘权限，仍**强烈建议优先调用通道 A（CLI / MCP）**，以获得自动分配 `[mem_YYYYMMDD_NN]` ID、原子写盘、自动写 `changelog.md` 与 `expected_etag` 保护。
3. **本地 Agent 直写守则**：若本地 Agent 确需直接修改文件，必须做到：① 遵守四不写铁律与容量上限；② 不修改、不删除用户手写自由文本；③ 正确维护 YAML Frontmatter 的 `revision` 与 `updated_at`；④ 先读再改并通过临时文件原子替换（`tmp + replace`），同时同步在 `changelog.md` 末尾追加一行摘要。

---

## 5. Agent 记忆治理生命周期

### 5.1 四不写铁律（绝对禁止写入记忆的内容）

外部 Personal Agent 在执行写入前必须自检，凡命中以下任一项一律禁止写入 Markdown 记忆：

1. **不抄录客观生理流水**：绝不将步数、心率、睡眠小时、HRV 毫秒数、VO₂max 或 0–10 准备度分抄写入记忆文件（防止与 SQLCipher 唯一事实源双写漂移；生理数据永远从 `/agent/v1/` 实时查库获取）。
2. **不记录一次性无影响闲聊**：例如“今天中午吃了一碗牛肉面”“刚才散步看见一只猫”等对未来 7 天以上健康指导无影响的信息。
3. **不写入临床诊断、疾病推断或用药处方**：例如禁止写“疑似心律不齐”“诊断为轻度焦虑”“每日服用某处方药”。仅允许记录用户主动自述的**非临床情境标签**（如“近期因膝盖旧伤不适暂停跳跃动作”“处于经期第 2 天”）。
4. **不跨成员读写**：严禁将某位家庭成员的作息、偏好或事件写入其他成员名下，也不得在主成员记忆中持久化他人健康隐私。

### 5.2 两级写入自治权

| 写入目标 | 触发场景与自治级别 | TTL 与用户告知要求 |
| :--- | :--- | :--- |
| **`active_context.md`**（短期活跃上下文） | **一级：自主写入（`status: confirmed`）**<br>用户明确告知的近期出差、倒时差、比赛备战、感冒休整、熬夜加班、连续主观疲惫或情绪压力。 | **强制写入具体 `过期: YYYY-MM-DD`**（默认事件结束日 `+1 天`，或常规 7–14 天）；Agent 写入后必须在当轮回复末尾用一行自然语言透明告知（例：`已记录：本周出差北京（至 12-07 自动过期归档）。`）。 |
| **`profile.md`**（长期稳定画像） | **二级 A：用户显式长期指令（直接 `confirmed`）**<br>用户在对话中明确要求长期记住（如“以后记住我周三晚上不安排高强度训练”“不要再催我早上跑步”）。 | 直接 `upsert_memory_entry` 写入 `profile.md`，并在回复中明示已更新长期偏好。 |
| **`profile.md`** 候选 | **二级 B：Agent 隐式归纳提炼（先写 `proposed`）**<br>Agent 从多天交互中观察到潜在长期规律（如连续 3 周周末晚睡、偏好精简bullet回复），但用户未明令“永久记住”。 | **禁止直接写入 `profile.md`**！必须先写入 `active_context.md` 的 `## 待确认记忆提议（Proposed Updates）` 分区（`status: proposed`，过期设 `14 天`），等待机主在 Mac `Agent 协作 → 个人记忆` 或对话中确认「采纳」后再转正。 |

### 5.3 容量预算、周度 Compaction 体检与异常处理

1. **软硬容量预算**：
   - 当 `profile.md` 超过 60 条（接近 80 条软上限）或字节数超过 12 KB（硬上限 16 KB）时，Agent 应在周复盘时主动提示机主合并或归档过期/重复旧条。
   - 当 `active_context.md` 的 `expired_pending_count > 0` 或超过 25 条时，优先执行归档整理。
2. **周度记忆体检（Weekly Compaction SOP）**：
   每周日晚/周一晨生成弹性周复盘 `weekly_review_YYYY_Www` 时，Agent 同步执行一次记忆健康检查：
   - 拥有 `memory:write` 时调用 `compact_member_memory`，把所有 `expires_at < today` 的短期条目自动迁入 `archive/YYYY-MM.md`；
   - 检查是否有停留超过 7 天的 `proposed` 待确认提议，在周复盘末尾附带 1 句话轻声提醒确认或忽略；
   - 巡检 `profile.md` 是否存在相互矛盾的目标或已过复核期的长期条目，仅提议合并，不擅自删除。
3. **异常与边缘场景处理**：
   - **Frontmatter 损坏或被手动误改**：任一活跃文件的 YAML 头无法解析、无法校验成员归属时，`GET /agent/v1/memory` 返回 `422 {"error":"memory_format_corrupted"}`，MCP 和 CLI 使用同一错误。Agent 可用其余已授权数据继续生成简报，并提示机主检查 YAML 头。仅机主桌面 `GET /local/v2/memory` 返回 `parse_warnings`，受损文档带有 `read_only: true`、`ownership_unverified: true` 标记及供修复的 `raw_text`。通道 A 写入端点在活跃文件头损坏时拒写并返回 422。
   - **`409 Conflict` 并发重试**：Agent 最多自动拉取重合并重试 2 次；仍冲突则停止写入并向用户说明“检测到本机文件刚被编辑，请稍后确认后再保存”。
   - **单条核心事实超长**：超过 160 字符时服务端返回 `400 invalid_entry_length`，Agent 必须自行提炼浓缩为单句关键事实后再提交。

---

## 6. 开箱即用完整文件样例（可直接初始化部署）

以下四份合成样例文件可直接作为系统初始化模板（`<memory_root>/MEMORY_SPEC.md` 及默认主成员 `owner/` 目录初始文件）。

### 样例 1：`<memory_root>/MEMORY_SPEC.md`（精简版，供外部/本机 Agent 查阅）

```markdown
# OpenHealthAgent 本机健康记忆规范（oha-memory-md-v1 速查）

本目录是机主与家庭成员**个人主观健康记忆的唯一事实源**（Mac 本机明文 Markdown），与 SQLCipher 生理数据库物理隔离。

## 目录结构
- `<member_slug>/profile.md`：长期稳定画像（简报必读；软上限 80 条 / 硬上限 16 KB）
- `<member_slug>/active_context.md`：短期活跃上下文与待确认提议（简报必读；强制 TTL；软上限 30 条 / 硬上限 12 KB）
- `<member_slug>/changelog.md`：只追加变更流（简报不加载）
- `<member_slug>/archive/YYYY-MM.md`：按月归档库（简报不加载）

## 操作协议
1. **优先使用同源接口**：通过 MCP 或 CLI 读取、增量更新和归档。相应工具为 `get_member_memory`、`upsert_memory_entry`、`archive_memory_entry`、`compact_member_memory`、`resolve_memory_proposal`。
2. **禁止整文件覆写**：每次变更必须基于最新 `expected_etag` 执行单条增量 patch；遇 `409 Conflict` 时重新拉取合并，严禁覆盖用户自由手写段落。
3. **四不写铁律**：
   - 不抄录客观生理数值（步数/心率/睡眠时长/HRV 请实时查 `/agent/v1/`）；
   - 不记录一次性无影响闲聊；
   - 不写临床诊断、疾病推断或用药处方；
   - 不跨 `<member_slug>` 目录读写。
4. **两级写入权限**：
   - 短期生活事件与主观体感：可直接写入 `active_context.md`（`状态: confirmed`），**必须带 `过期: YYYY-MM-DD`**，并在回复末尾一行透明告知用户。
   - 长期画像变动：仅用户显式要求长期记住时直接写 `profile.md`；Agent 自行归纳的长期建议一律先写入 `active_context.md` 的「待确认记忆提议（`状态: proposed`）」，待用户确认后再转正。
```

### 样例 2：`<memory_root>/owner/profile.md`

```markdown
---
schema_version: "oha-memory-md-v1"
member_slug: "owner"
member_id: "84919e7b-2941-4210-90f8-3a9a8eab5324"
doc_type: "profile"
revision: 4
updated_at: "2026-12-04T08:30:00+08:00"
updated_by: "agent:openclaw"
---

# 机主 · 长期健康背景画像

> 说明：本文件支持在 Obsidian 等编辑器中直接修改补充。带有 `` `[mem_...]` `` 编号的行由系统与 Agent 协同维护，无编号的自由段落与备注会被系统永久原样保留。

## 目标（Goals）
- `[mem_20261115_01]` **未来 3 个月重点提升力量维持时长（每周 2 次 ≥30 分钟抗阻）并稳定 23:15 前入睡** | 生效: 2026-11-15 | 过期: 2027-02-15 | 状态: confirmed | 来源: mac-ui
- `[mem_20261120_02]` **维持 Zone 2 有氧耐力基础，不盲目追求高配速刷量** | 生效: 2026-11-20 | 过期: 长期 | 状态: confirmed | 来源: agent:openclaw

## 运动与作息画像（Lifestyle & Baseline）
- `[mem_20261115_03]` **工作日通常 07:15 起床，偏好傍晚 18:30–19:30 进行训练** | 生效: 2026-11-15 | 过期: 长期 | 状态: confirmed | 来源: manual-edit
- `[mem_20261122_01]` **自述偏好下午 15:00 后避免咖啡因，以便按计划入睡** | 生效: 2026-11-22 | 过期: 长期 | 状态: confirmed | 来源: agent:openclaw

我的习惯补充笔记：周末通常会在周六上午和朋友慢跑一次，不固定时间，周日尽量安排低强度散步恢复。

## 沟通与教练偏好（Preferences）
- `[mem_20261115_04]` **晨间简报控制在 3 条要点以内，先讲结论与基线偏离，不复述原始步数/时长流水** | 生效: 2026-11-15 | 过期: 长期 | 状态: confirmed | 来源: mac-ui
- `[mem_20261118_01]` **状态偏离或疲惫时禁止催练，优先给出温和恢复替代选项** | 生效: 2026-11-18 | 过期: 长期 | 状态: confirmed | 来源: agent:openclaw

## 生理情境与非临床背景（Health Context）
- `[mem_20261116_01]` **左膝既往劳损史（自述背景），高冲击跳跃与连续下坡跑需谨慎控制频次** | 生效: 2026-11-16 | 过期: 长期 | 状态: confirmed | 来源: manual-edit

## 长期约束与防线（Guardrails）
- `[mem_20261115_05]` **所有建议严格限定在日常作息与运动恢复管理，不输出临床评估或补充剂/药物剂量建议** | 生效: 2026-11-15 | 过期: 长期 | 状态: confirmed | 来源: mac-ui
```

### 样例 3：`<memory_root>/owner/active_context.md`

```markdown
---
schema_version: "oha-memory-md-v1"
member_slug: "owner"
member_id: "84919e7b-2941-4210-90f8-3a9a8eab5324"
doc_type: "active_context"
revision: 3
updated_at: "2026-12-04T09:10:00+08:00"
updated_by: "agent:openclaw"
---

# 机主 · 短期活跃上下文

> 提示：本文件记录短期日程与近期体感，每条必须设置明确过期日。过期条目会在周度整理或点击「整理过期项」时自动归档至 `archive/YYYY-MM.md`。

## 近期日程与环境变化（Events）
- `[mem_20261204_01]` **12-04 至 12-06 出差北京，晚间存在商务餐叙，睡前作息可能延后约 45 分钟** | 生效: 2026-12-04 | 过期: 2026-12-07 | 状态: confirmed | 来源: agent:openclaw

## 近期主观体感与压力（Mood & Energy）
- `[mem_20261203_02]` **自述本周二夜间长途飞行后肩颈偏紧、主观精力略低于平时** | 生效: 2026-12-03 | 过期: 2026-12-10 | 状态: confirmed | 来源: agent:openclaw

## 待确认记忆提议（Proposed Updates）
- `[mem_20261204_02]` **建议将「周三晚间固定安排低强度拉伸或完全休息（不安排高强度间歇）」纳入长期作息画像** | 生效: 2026-12-04 | 过期: 2026-12-18 | 状态: proposed | 来源: agent:openclaw
```

### 样例 4：`<memory_root>/owner/changelog.md`

```markdown
# 机主 · 记忆变更流水（只追加）

- 2026-11-15T10:00:00+08:00 | mac-ui | upsert | profile | `[mem_20261115_01]` 新增长期目标（未来3个月提升力量维持与入睡规律）
- 2026-12-03T21:40:00+08:00 | agent:openclaw | upsert | active_context | `[mem_20261203_02]` 新增短期体感（飞行后肩颈偏紧、精力略降，TTL至2026-12-10）
- 2026-12-04T08:30:00+08:00 | agent:openclaw | compact | archive/2026-11.md | 自动归档 2 条 11 月已过期短期条目
- 2026-12-04T09:10:00+08:00 | agent:openclaw | upsert | active_context | `[mem_20261204_01]` 新增出差北京事件；`[mem_20261204_02]` 提交长期作息提议待确认
```
