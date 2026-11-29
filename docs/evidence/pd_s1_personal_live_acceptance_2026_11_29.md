---
evidence_id: pd-s1-personal-live-acceptance-2026-11-29
work_packages: [PD-S0, PD-S1]
checked_at: "2026-11-29"
code_baseline: 64afd037452edab2e888065fb7dec03f7b3f23a1
worktree_state: clean
environment: 本机登录 Railway CLI 5.71.0、Railway MCP、Orca 内置浏览器、实体主力 iPhone（iPhone Air）、Mac SQLCipher 运行时及沙箱 Worker
data_class: personal
commands:
  - command: make docs-check
    result: PASS
    exit_code: 0
  - command: make contract-mirrors
    result: PASS
    exit_code: 0
  - command: python3 scripts/docs_check.py --changed
    result: PASS
    exit_code: 0
observations:
  - channel: Railway CLI 5.71.0 与 Railway MCP list_projects 只读核查
    observed_at: "2026-11-29 17:02–17:05 CST"
    result: OBSERVED
    summary: 来源为本会话独立只读 Researcher 三通道实测（脱敏摘要留痕于本地私有 pd-s0-readonly-check-2026-11-29.json）。旧 RW2 项目 openhealthagent 已不在 MCP 活动项目列表；CLI GraphQL 证实 deletedAt 为 2026-11-25 23:36:59 CST，已过 48 小时软删窗口。
  - channel: Railway CLI list --json 活动项目计数复核
    observed_at: "2026-11-29 20:00 CST"
    result: OBSERVED
    summary: CLI list --json 证实当前活动项目数为 1 且不含旧 RW2 项目 openhealthagent，已删项目列表为空。
  - channel: Orca 内置浏览器 Railway Dashboard 与 Usage 页面
    observed_at: "2026-11-29 17:02–17:05 CST"
    result: OBSERVED
    summary: Dashboard 无活动旧项目；实时用量周期为 Nov 04–Nov 30，当前 Usage $0.76、Current Bill $0.00，Trial Plan 剩 5 days or $4.24。
  - channel: 实体主力 iPhone（iPhone Air）与 Mac SQLCipher 独立运行时实测
    observed_at: "2026-11-29"
    result: PARTIAL
    summary: 完成四类真实数据闭环、离线断网杀 App 保批次、Mac 停机积压追平与二次停启幂等、前台与网络恢复自动同步（4 项 PASS）；已发布结果快照中步数与睡眠未自然出现零值，方案 B 真实零值渲染缺口维持 PARTIAL。
result: PARTIAL
limitations:
  - 主力机最新发布结果快照覆盖的观察天数中，步数与睡眠的四个缺项/零值布尔标志均为 false，未在已发布快照中自然观测到 0 步或 0 睡眠（不对未逐日检查原值的全部 14 天配置回溯窗口作推论）；严守不注入假数据红线，方案 B 真实自然零值渲染缺口维持 NOT_OBSERVED。
  - 手机「同步」页在队列清零 0/0/0 时仍显示「本机读取或受保护存储暂不可用、读取位置与队列保留」提示，未人工干预或改动代码，列为待跟进观察项。
  - 初始采集配置回溯 14 天、发布窗口最多 7 天（T2/T3 最新发布覆盖 1 天），本轮证明已排队上传积压全量追平，不声称全部历史分页已耗尽，亦不将全部心率行追加归因于单次走动。
  - 历史阶段 A 探查工具输出曾出现私有路径与公开云标识（无秘密、无健康原值/日期），独立产物及本归档报告复扫 0 命中。
  - Personal Team 证书到期提醒：Mac 签名 profile 到期 2026-12-01，iOS 到期 2026-12-06；Railway Trial 剩 5 days or $4.24（日常使用需转 Hobby）。
  - 旧 RW2 项目物理擦除与删除后单位时间计费无法由外部 API 自证；Nov 04–Nov 30 账单周期未结束，最终出账待 2026-11-30 周期结束后复核。
---

# PD-S0 续查与 PD-S1 个人真实数据实机验收归档记录

2026-11-29，完成 PD-S0 只读续查与 PD-S1 个人真实数据最小验收实测。总体结论保持 **`PARTIAL`**：PD-S0 证实旧 RW2 已过 48 小时软删窗口，待 2026-11-30 周期结束后复核最终账单出账；PD-S1 在实体主力 iPhone 与独立 Mac 运行时跑通四类真实数据闭环、离线断网杀 App 保批次、Mac 退出/重启追平积压与幂等不翻倍、前台/网络恢复自动触发同步（4 项 `PASS`），但主力机最新发布结果快照覆盖的观察天数中四个缺项/零值标志均为 false，未自然出现 0 步或 0 睡眠，严格坚守不注入假数据红线，方案 B 真实自然零值渲染仍为 `NOT_OBSERVED`，故整包总评记为 `PARTIAL`。

本记录依据现场只读回读与独立验证报告脱敏归档。`code_baseline` 为包含 PR #49 与 PR #50 的 `main@64afd037452edab2e888065fb7dec03f7b3f23a1`。`worktree_state: clean` 指实测执行期间主工作树保持干净 `main@64afd03` 快照；front matter 中 `commands` 列出的三项静态文档校验（`make docs-check`、`make contract-mirrors`、`python3 scripts/docs_check.py --changed`）是在独立文档分支 `codex/pd-s1-live-evidence` 针对本轮文档归档执行的，不替代业务代码或真机运行验收。

---

<a id="pd-s0-2026-11-29-check"></a>
## 一、PD-S0 2026-11-29 只读续查

### 1. 核查边界与通道

核查分别于 2026-11-29 17:02–17:05 CST（独立只读 Researcher 通过本机登录的 Railway CLI 5.71.0、Railway MCP `list_projects` 与 Orca 内置浏览器 Railway Dashboard 三通道实测）及 20:00 CST（CLI `railway list --json` 活动项目计数复核，证实活动项目数为 1 且不含旧 RW2 项目 `openhealthagent`）执行；脱敏摘要留痕于本地私有 `pd-s0-readonly-check-2026-11-29.json`，不冒充外部导出原件。全过程未创建、修改或恢复旧资源，未发起任何业务写操作。

### 2. 旧 RW2 项目删除状态

1. **活动列表比对**：
   - Railway MCP `list_projects` 返回活动项目不含旧 RW2 项目 `openhealthagent`；CLI `railway list --json` 复核证实活动项目数为 1 且已删项目列表为空。
   - Orca 内置浏览器 Dashboard 活动项目列表亦不包含旧 RW2。
2. **GraphQL 删除时间戳**：
   - 通过 Railway CLI GraphQL 查询 `projects(includeDeleted: true)`，返回旧项目删除记录：
     `deletedAt = "2026-11-25T15:36:59.901Z"`（北京时间 2026-11-25 23:36:59 CST）。
   - 距 2026-11-23 23:36:24 CST 提交软删除已超过原定 48 小时宽限期，平台已按计划将旧项目移出活动状态。
3. **未证实项**：
   - 历史恢复列表与删后单位时间计费（API 返回 `Project not found`）均未由外部 API 独立证实；依据 [0007 个人自用精简路线](../decisions/0007-personal-daily-v1-scope.md) 的平台可见性边界，不向公有 PaaS 追证物理存储擦除。

### 3. 计费周期与用量实测

| 项目 | 2026-11-23 删前快照 | 2026-11-29 实测观察 | 状态与说明 |
| --- | --- | --- | --- |
| 实时计费周期 | Nov 04–Nov 24 | **Nov 04–Nov 30** | 平台周期调整，截至 11 月 29 日周期尚未完全结束 |
| 全工作区 Current Usage | $0.70 | **$0.76** | 包含新旧资源合并用量 |
| 旧 RW2 项目用量 | $0.6963 | **$0.70020456** | 较 2026-11-23 删前快照（$0.6963）高 $0.0039；删后单位时间计费 API 返回 Project not found，停止计费尚未独立证实 |
| 抵扣后 Current Bill | $0.00 | **$0.00** | 保持抵扣后零出账 |
| Billing 历史与支付方式 | 无 | 无支付方式、无账单历史 | 仍未绑定商业卡 |
| Trial Plan 余额 | 11 days or $4.30 | **5 days or $4.24** | 额度充足，正常递减 |

### 4. PD-S0 续查结论

旧 RW2 软删已过宽限期并脱离活动状态，但由于 **Nov 04–Nov 30** 账单周期尚未完全结束，最终出账发票仍待周期结束后核对。**PD-S0 继续保持 `IN_PROGRESS / PARTIAL`**，待 2026-11-30 周期结束后复核最终账单与停止计费。

---

## 二、ADR 0007 前置决策落实与代码基线

1. **代码基线合并**：
   - PR #49（iOS 个人只读模式、UI 状态切换与只读授权支持）已合并入主线。
   - PR #50（后端/Mac/Relay/Swift 个人模式支持、严格 `external_uuid` 等时替换与防重放修复）已合并入主线。
   - 共同形成实测基线 `main@64afd037452edab2e888065fb7dec03f7b3f23a1`。
2. **机主明确拍板 ADR 0007 待决项**：
   - 机主于 2026-11-24 明确确定：个人 Mac SQLCipher 仓库采用 **「仅本地存储、磁盘故障后从 Apple Health 重建（不留云端明文副本）」**。
   - 机主明确授权开展 PD-S1 单一长期个人 Railway Relay 部署与真实只读数据实机验收，严格限定在只读采集与本地处理，坚守零模型调用、零 HealthKit 写入、零人工假数据样本注入。

---

## 三、PD-S1 部署演进：从备用机骨架到主力机重绑上线

### 1. 2026-11-24 早期备用机骨架跑通

2026-11-24，早期备用实体 iPhone（iPhone XS Max，近 14 天自然无健康数据）的空批次骨架与缺项显示对照验证来自**历史归档私有独立验证报告**（相对私有目录 `archive-2026-11-24-empty-device/logs/pd-s1-verification-report.md`，2026-11-29 主力机独立验证未重测备用机，仅作历史引用保留）：
- 跑通上传 → A1 → Mac SQLCipher → A2 → 沙箱 worker → 密文结果回程闭环；
- 缺项显示对照：Mac 发布快照中步数和睡眠缺项标志均为 `true`，手机端实际显示对应缺项，对照一致；
- 追平后验证干净停止与重启幂等；
- 因备用机近 14 天自然无健康数据，四类有效事实行数均为 0，整体记为 `PARTIAL`；明确说明历史缺项显示证据不能替代真实自然零值渲染验证。

### 2. 2026-11-29 主力机重绑与安全上线

为推进真实个人数据端到端闭环，2026-11-29 切换至主力实体 iPhone（iPhone Air），按严格安全规范完成重新配置与上线：

1. **旧运行时停止与旧密钥精确删除**：
   - 干净停止旧 Mac 运行时，确认进程完全退出且 `127.0.0.1:18789` 拒绝连接；
   - 经已签名个人 bridge 按旧 warehouse 与 key ID 精确删除 6 项旧个人 Keychain 条目（consumer、receipt、recipient、result_signing、warehouse、worker），逐项回读确认全部返回 `-25300`（未找到项），私钥未向终端或日志输出；
   - 旧空设备私有产物完整归档，工作目录干净重建。
2. **云端中转重新绑定**：
   - 脱离旧云卷（平台延迟删除计划于 2026-12-01 执行），移除旧 `OHA_RELAY_CONFIG`，核实默认入口 fail-closed；
   - 挂载全新 500 MB 空卷于 `/data`；
   - 干净 `main@64afd03` 导出 608 个普通文件并执行一次性空卷初始化，日志出现 `PERSONAL_RELAY_VOLUME_INITIALIZED uid=10001 gid=10001`；
   - 切回非 root 默认运行时：核查 `/proc/1/status` 中 Real/Effective/Saved/FS 的 UID 与 GID 四项全为 `10001`，无 staged changes，无残留初始化变量，公网 `/healthz` 响应 `200`（`status=ok`）。
3. **主力机重新签名与授权**：
   - 使用机主 Personal Team 身份重新签名并安装 `local.openhealthagent.HealthBridge`（iOS profile 有效至 2026-12-06，Mac profile 有效至 2026-12-01）；仅安装并操作本 App，未接触手机其他应用或数据；
   - 机主完成四类共 15 项 Apple HealthKit 只读授权，页面逐项核对无任何写入开关；
   - 规范核对 Mac 与手机端 Offer 指纹完全匹配；
   - 经受信任 USB 只读导出公开配对投影并执行 `finalize-pairing`（退出码 0，`synthetic_only=false`）。
4. **Mac 本地运行时常驻启动与密钥安全激活**：
   - Mac `mac_admin init` 成功，SQLCipher 文件头经二进制校验确认为加密格式，无明文 SQLite 回退；
   - 启动 `mac_runtime` 与沙箱 `MacSyntheticWorker --personal-worker`，两进程均为独立 Session（`PPID=1`），标准输出与错误重定向至 `/dev/null`，本机 `/healthz` 响应 `200`（`status=ok`，`processor=idle`）；
   - 机主私下完成上传密钥输入并保存，未通过工具或日志传递敏感明文；收口时剪贴板清空为 `0 bytes`，日志与产物全量密钥泄露扫描 **0 命中**。
5. **执行异常与纠正记录**：
   - 一次性初始化部署触发：Dashboard 快捷操作合成导致直接触发部署，观察到唯一初始化标记与 SUCCESS 后立即停止重复初始化，清理 13 项改动并通过 `skipDeploys=true` 提交，无额外初始化；
   - 源码部署权限纠正：首次默认运行时部署因导出文件误设 0600 产生权限错误，已纠正源码普通文件为 0644、可执行文件为 0755（目录 0700，秘密配置 0600），仅重部署默认运行时即取得 SUCCESS 与非 root 证据，未重跑空卷初始化。

---

## 四、PD-S1 2026-11-29 实体主力机五项个人最小验收

### 1. 逐项验收结论汇总

| 验收项 | 结论 | Worker 直接实测依据 | 机主目视确认 / 来源说明 | 剩余边界与限制 |
| --- | --- | --- | --- | --- |
| **#1 四类真实数据端到端闭环** | **`PASS`** | 四类有效事实表行数均 > 0；上传 → A1 → Mac SQLCipher → A2 → 确定性任务 → 密文结果发布全程 134 批一一对应 | 机主明确确认结果页 `ready` 无报错，步数与睡眠正值非空展示 | Worker 未进入结果页查看健康明细，避免接触健康原值 |
| **#2 真机真实零值 / 缺项自然对照（方案 B）** | **`PARTIAL`** | Mac 最新发布快照四个缺项/零值布尔标志均为 `false` | 机主目视确认四个「否」，与 Mac 布尔标志完全一致；11 月 24 日备用机缺项显示对照来自历史归档私有报告（未在 11 月 29 日重测） | 已发布结果快照覆盖的观察天数（T0 2 天、T2/T3 1 天）中未自然出现 0 步或 0 睡眠（不对未逐日检查原值的全部 14 天作推论），历史缺项显示不能替代零值验证，坚守不写入假数据红线，方案 B 真实 0 值渲染仍为 `NOT_OBSERVED` |
| **#3 飞行模式断网重试与杀 App 重开保批次** | **`PASS`** | 恢复网络后增量自动入库，全表 `external_uuid` 零重复，同步队列收敛至 `0/0/0` | 机主明确确认开启飞行模式并关闭 Wi-Fi/蜂窝、自然走动入队、离线强杀并重开后待上传保留，恢复网络回前台且未点手动同步 | 物理断网与离线保留状态由机主操作并确认 |
| **#4 Mac 退出/重启自动追平云端积压且幂等不翻倍** | **`PASS`** | Mac 停机仓库冻结于 102 批，重启前手机同步页实测待上传 0 / 等待 Mac 32 / 需处理 0，重启全量追平至 134 批，二次停启 T3 - T2 全部计数严格 `+0` | 不依赖机主读取数据库 | 重启前实测手机「同步」页为待上传 0 / 等待 Mac 32 / 需处理 0 且 SQLCipher 冻结于 T1（102 批，+0），重启后追平的 +32 批与此对应；未经批次级分组溯源，不假定也不拆分这 32 批各自来源于 T1 前既有队列还是离线重测后新增上传 |
| **#5 前台 / 网络恢复触发同步** | **`PASS`** | 未点击手动同步，网络恢复回前台后独立观测到自动推进及队列清空 | 机主确认恢复网络回前台且未点击手动同步 | 仅覆盖已解锁前台与网络恢复场景，不宣称 BFU 后台静默拉取 |

### 2. T0 → T1 → T2 → T3 脱敏系统计数与事实表行数对照

所有指标均为**数据库表行数与系统计数**，绝非步数、心率或睡眠的实际测量数值。

| 指标项 | T0（初始基线） | T1（Mac停机前） | T2（重启追平后） | T3（二次停启静置） | T1 - T0 | T2 - T1 | T3 - T2 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `batches_count`（批次数） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `receipts_published_count`（A2回执数） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `jobs_count`（任务总数） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `jobs_completed_count`（完成任务数） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `completions_count`（完成记录数） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `results_published_count`（已发布结果） | 62 | 102 | 134 | 134 | +40 | +32 | **+0** |
| `audit_rows_count`（审计总行数） | 248 | 408 | 536 | 536 | +160 | +128 | **+0** |
| `steps`（步数有效事实表行数） | 956 | 956 | 957 | 957 | +0 | +1 | **+0** |
| `heart_rate_bpm`（心率有效事实表行数） | 1000 | 2500 | 4351 | 4351 | +1500 | +1851 | **+0** |
| `health_sleep_segments`（睡眠片段事实表行数） | 343 | 343 | 343 | 343 | +0 | +0 | **+0** |
| `health_workouts`（体能训练事实表行数） | 2 | 2 | 2 | 2 | +0 | +0 | **+0** |

- **审计动作细分**：T2 与 T3 的 `relay.batch.commit`、`worker.task.claim`、`worker.task.complete`、`relay.result.publish` 各为 134 行，四项合计严格等于 536 行。
- **排重完整性**：T0 至 T3 各快照中，`health_samples`、`health_sleep_segments`、`health_workouts` 按 `external_uuid` 分组的重复组数全程均为 **`0`**。

### 3. 实机恢复与幂等测试详细过程

1. **Mac 停机与积压冻结（T1）**：
   - T1 锁定（Mac 停机前）时手机「同步」页已有分页自动上传中的队列（实测待上传 `18`、等待 Mac `48`、需处理 `0`）；
   - 随后 Mac 干净停止 `mac_runtime` 与 worker 两个进程，本机 `127.0.0.1:18789` 实测 connection refused；公网中转 `/healthz` 持续返回 `200`（`status=ok`）；
   - SQLCipher 仓库在只读模式下冻结于 T1（102 批），所有系统计数与四类事实增量严格为 `+0`；
   - 机主完成离线飞行模式走动、杀 App 重开与恢复网络操作；重启 Mac 前独立 Worker 实测手机「同步」页为 `待上传 0 / 等待 Mac 32 / 需处理 0`，且 SQLCipher 仍严格冻结于 T1（102 批，`+0`）；
   - 重启前实测手机「同步」页为待上传 0 / 等待 Mac 32 / 需处理 0 且 SQLCipher 冻结于 T1（102 批，+0），重启后追平的 +32 批与此对应；未经批次级分组溯源，不假定也不拆分这 32 批各自来源于 T1 前既有队列还是离线重测后新增上传。
2. **首次重启与积压全量追平（T2）**：
   - 分离启动 Mac 进程，在 4 分钟限定时间内自动完成积压追平，本机 `/healthz` 恢复 `200`（`processor=idle`），连续间隔至少 10 秒的快照完全一致；
   - 手机端等待 Mac 计数自动归零，全队列收敛至 `0/0/0`，全程未点击手动同步；
   - 仓库批次增加 32（达到 134 批），步数事实行增加 1、心率事实行增加 1851，四类事实表去重为 0。
3. **二次停启与严格幂等验证（T3）**：
   - 再次干净停止两进程并确认完全退出，随后再次分离启动；
   - 验证两进程 `PPID=1`，标准输出/错误均为 `/dev/null`，本机恢复 `200 idle` 并静置 ≥15 秒；
   - T3 相对 T2 的全部批次、回执、任务、结果、审计以及四类事实行数严格 **`+0`**，重复组数仍为 0，手机队列维持 `0/0/0`。

---

## 五、保留限制与后续观察项

1. **方案 B 真实自然零值真机渲染未自然观测**：
   主力机最新发布结果快照覆盖的观察天数（T0 覆盖 2 天，T2/T3 覆盖 1 天）中，步数与睡眠的四个缺项/零值布尔标志均为 false，未在已发布快照中自然观测到 0 步或 0 睡眠（不对未逐日检查原值的全部 14 天配置回溯窗口作推论）；严守不注入合成样本与不写入假数据红线，方案 B 真实自然零值渲染缺口维持 `NOT_OBSERVED`，PD-S1 总体结论记为 `PARTIAL`。
2. **手机同步页状态提示待观察**：
   手机「同步」页在待上传、等待 Mac、需处理三个计数均收敛为 0 时，页面仍保留一条「本机读取或受保护存储暂不可用、读取位置与队列保留」提示。Worker 未人工介入调试或修改代码，列为后续阶段日常观察项。
3. **回溯窗口与历史分页覆盖**：
   初始采集配置回溯 14 天，发布窗口最多 7 天（T2/T3 最新发布实际覆盖 1 天）。本轮证明排队上传的积压全量追平，不声称全部历史分页已耗尽，亦不将全部心率行追加归因于单次走动。
4. **历史探查工具轨迹备注**：
   阶段 A 读取历史私有资料时，工具内部文字轨迹曾出现私有路径与公开云标识（无秘密、无健康原值/日期）；独立验证最终产物及本入库报告经严格脱敏扫描，敏感标识与秘密 **0 命中**。
5. **运维到期日提醒**：
   - Personal Team Mac 签名 profile 到期时间：`2026-12-01 13:14:07 UTC`（北京时间 21:14:07）；
   - Personal Team iOS profile 到期时间：`2026-12-06 09:36:38 UTC`（北京时间 17:36:38）；
   - Railway Trial Plan 剩余 `5 days or $4.24`（长期日常自用需在到期前绑定支付方式升级 Hobby）。
