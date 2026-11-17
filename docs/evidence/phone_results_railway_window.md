---
evidence_id: phone-results-railway-window-2026-11-15
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-15"
cleanup_checked_at: "2026-11-17"
code_baseline: ff86caf6d211365c49d12be9bfc5696c9569eea7
worktree_state: clean
environment: Railway Full Trial 独立环境、已签名实体 iPhone XS Max、Mac 原生 Keychain 与 SQLCipher
data_class: synthetic
commands:
  - command: phone_results_remote_probe.py run 的 private、public、verify-private、verify-public、revoked-private 与 revoked-public 阶段
    result: PASS
    exit_code: 0
  - command: phone_results_remote_readback.py 对运行 PID 1、原卷与私网、公网、撤销、单手机配置执行只读核对
    result: PASS
    exit_code: 0
  - command: rm5_iphone_core.py run --session "$RM5_IOS_SESSION" 的实体原生 XCTest 和两批 Outbox 读回
    result: PASS
    exit_code: 0
  - command: phone_results_mac_session.py 由本轮固定 origin、仓库与逻辑卷驱动两批入库、独立 worker、错峰取件及清理
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 实体 iPhone 的 Railway HTTPS 正常结果闭环 C07 通过。各工作包原全量验收继续保持 PARTIAL。
  - 实体 iPhone 实际零值显示未测。D01–D10 异常与恢复、Mac 睡眠和 iPhone 首次解锁前继续后置。
  - sealed 值可供 builds 和 deployments 使用。可见日志和运行文件扫描的结论限于已观察范围。
  - 业务部署在 6 小时内停止，项目删除与 GitHub App 卸载超窗。卷实例删除和最终账单仍待核实。
---

# Railway 手机结果回程远端合成验收

**2026-11-15，C07 的实体 iPhone Railway HTTPS 正常业务闭环通过。** 固定审核提交 `ff86caf` 由 [PR #43](https://github.com/shuanzi/OpenHealthAgent/pull/43) 合并到 main，运行源码保持干净。使用独立合成数据仓库、一次性密钥和合成步数／睡眠，模型调用为零。远端及真机的结论归于该版本，后续文档提交只记录本轮证据。[执行计划](../deployment/relay_phone_results_remote_plan.md) · [脱敏结果与原始工件散列](phone_results_railway_window.json)

## 核心业务功能

| 阶段 | 实际结果 |
| --- | --- |
| 配对与有线交接 | Mac 和手机固定审核 SHA，手机核对 v2 offer 指纹。确认远端设为单手机归属后，Mac 经有线 USB 将一次性上传凭据的 HPKE 密文交给隔离签名 Debug App。手机完成原生导入。描述文件与有效签名实际核对，完整 XCTest 1 项通过，退出 0。 |
| 两批上行与入库 | 每批手机 Outbox 独立读回 `1 → 1 → 0`，分别为待上传、持久 A1 后保留、验签 A2 后仅对应批次释放。A1 时云端 A2 槽仅有全零预留。启动 Mac 前均有云卷上的 queued 与原密文散列。SQLCipher `4.20.0 community` 分别提交一条合成步数样本和一条合成睡眠片段，两个 `commit_id` 各有入库及结果发布审计。 |
| 入库与分析分离 | 两批都先显示 Mac 已入库、等待结果，云卷上对应 A2 持久且结果槽为空，随后才启动各自的独立签名 worker。两个 worker 退出 0，持久 job 完成。第二批等待期间手机仍显示第一份，并提示有更新批次等待。 |
| 两份结果 | 手机通过 Railway 可信 HTTPS 主动取回，使用 v2 绑定在本机验签、解密和显示。首份为 2026-11-09 的 1234 步、睡眠「暂无数据」，第二份为同日 1234 步、睡眠 1 小时。截图、界面完成时间、SQLCipher 任务快照、A2 锚点及云卷密文散列相符。 |
| 停 Mac 后首次取回 | 北京时间 23:21:38.304 停止 Mac owner 与 worker，独立观察进程消失且 loopback 拒绝连接。23:22:14.395 读取 Railway 卷，第二份与停机见证的密文散列和期限相符。23:23:06.957 实体手机仍从首份缓存起步，此次刷新首次获取第二份，确认序由 1 到 2。该步骤验证已发布对象在 Mac 处理进程退出后的存取。 |

文档中的核心通过由真机、Mac 和 Railway 三侧证据共同支持。原生驱动的单端报告仍将后端单列为 `NOT_RUN`、整包为 `PARTIAL`，其历史输出保留原样。实际首轮局域网结果和较早的 RM5 实体 C01–C06 验收见原报告。[实体局域网结果](phone_results_lan_normal.md) · [此前 RM5 远端结果](rm5_final_remote_window.md)

## 安全门禁

- **固定版本与隔离。** 独立环境运行结果 profile、单 relay 副本与新 500 MB 卷，使用同一审核提交的私有源码构建。只在一次性初始化时用受控引导权限，业务 PID 1 实测 UID/GID 10001。Mac 使用新合成 SQLCipher 库与原生 Keychain。独立 worker 的六项边界检查通过。手机和 Mac 的结果解密、签名或 SQLCipher 私钥没有进入平台。
- **实际双入口。** 私网先验 42 项通过，卷中已有前两条结果和第三条 A2，第三条结果为空。此后开启临时域名，HTTPS 28 项通过并首次发布第三份结果。两侧独立 GET 4 项均通过，三条 A2、原密文和签名期限对应同一预检实例与卷。HMAC、即时 nonce 重放、签名时间窗、角色、跨设备/代次、坏结果签名、无列表及方法/路径限制按实测记录。原 G04 的伪造与错绑 A2 仍以既有聚焦证据为准，本轮实体使用的是有效 A2。合法 healthz 与工作流保持可用。
- **控制撤销再切手机。** 三个控制配对及四项 HMAC 持久撤销，两侧各 5 项通过，三份控制密文逻辑清除，原 A2 与期限保留。临时探针停止，密封输入移除。切入实际手机前读回新实例、同一仓库和卷、唯一 v2 归属，以及本机公开绑定散列。真实手机的两个结果来自其独立业务批次。
- **可见泄露检查。** 本轮六项合成 HMAC 及编码在 12 个 build/runtime 日志流和 1 个手机 HTTPS edge 流中共 465 行，零命中。实体 XCTest、附件和本机日志等 116 项工件扫描实际上传凭据及编码、指定前缀均零命中。另检查 11 个可读运行文件，范围仅为手机阶段两项 HMAC，零命中，未扫描控制四项 HMAC。早期预检实例 edge 日志查询为空，门禁结论由独立 HTTP 和 SQLite 取证支持。手机业务实例的可见流量中另有一条 `/env` 返回 404。sealed 构建可见性、未取得的镜像层及底层保留按原范围待核实。

## 用户要求后置的异常与恢复

断网、前后台/重开恢复、崩溃与重启、重部署持久性、业务重复投递、租约竞争或到期、回执丢失、队列与回执过期、容量和 Mac 睡眠继续后置。iPhone 首次解锁前继续暂缓。实体正常显示还缺实测零值，已有本地和模拟器证据保留。已通过的历史报告保持原范围。RM3、RM4、RM5 和手机结果整包继续 `PARTIAL`。

## 运维与清理

### 11 月 15 日运行与停机

- **窗口。** 11 月 15 日 22:50:55（北京时间）在首次云写前开始计时，6 小时／$1 为操作预算。计划以预计 $0.80 或次日 03:50:55 的较早时点触发清理，截止为 11 月 16 日 04:50:55。本窗口未调整工作区费用限制。北京时间 23:31:05 停机后的读回显示本轮项目用量约 $0.000268。该值为已记录资源用量，最终账单仍待平台结算。
- **GitHub 授权偏差。** 安全审计显示 22:47 新安装与用户授权，安装页最初实际为 All repositories。22:49 收窄为仅 `shuanzi/OpenHealthAgent`，重新进详情核查单仓库后才开始 Railway 写入。短时宽权限发生在部署前，无法观测平台在此期间是否访问了其他仓库。清理仅针对本轮新增安装和对应用户授权。
- **端侧回读。** Mac 六项合成 Keychain 均已删除并读回缺失，本轮 SQLCipher、受限凭据与控制文件、清理 journal 和临时运行目录均移除，owner、worker、协调器及临时防睡眠进程结束。实体隔离 App 的合成 scope 为空、USB 密文残留为零，测试结果与脱敏证据保留。
- **当日平台回读。** 两服务下六条本轮部署记录均为 `REMOVED`，最后一条 relay 部署于北京时间 23:26:50.480 停止，开窗后 35 分 55.480 秒。运行配置变量名和待提交变更均为空，域名 `/healthz` 返回 404。本轮 SSH 公钥撤销已读回，本机临时密钥删除。GitHub 新增用户授权已撤销。App 卸载弹出原生确认框，自动操作超时，回读安装仍在，转由用户手工卸载。Railway 连接器拒绝删除域名，返回 `Cancelled — the user did not approve this action. No changes were made.`。当日读回时，独立项目、域名及 500 MB 卷仍待手工删除。本轮服务停机前后，原 RW2 快照一致。

### 11 月 17 日清理回读

以下为北京时间 10:19 左右的只读复核。

- **Railway 项目。** 用户完成手工删除确认。Railway `Project.deleted` 审计事件为 11 月 17 日 10:06:26.414（北京时间），晚于 6 小时截止 29 小时 15 分 31.414 秒。活动项目页仅列原 RW2，原项目、两服务部署和卷标识与开窗前相同。按原环境查询返回 `Project not found`，六个部署和对应实例均为 `REMOVED`，旧域名 `/healthz` 返回 404。底层 API 仍能查询本轮项目及两个服务与域名的元数据。项目 `deletedAt` 原值为 `2026-11-19T02:06:26.951Z`，是回读时的未来值，与上述审计事件时间分开记录，不能由此确定最终回收时间。
- **卷。** 原独立卷实例仍返回 `READY`、`deletedAt=null`、`isPendingDeletion=false`，记录大小约 41.54 MB。卷实例删除和物理回收待核实。本次只读复核未恢复项目或更改资源。
- **GitHub。** 本轮 App 安装详情返回 404，已安装及已授权应用列表均未见 Railway。Railway 的个人与工作区 SSH 公钥列表均为空，本机临时 SSH key 仍缺失。安全日志记载本轮安装于 11 月 17 日 10:08:55（北京时间）卸载，晚于 6 小时截止 29 小时 18 分钟。业务部署已于 11 月 15 日在窗口内停止。项目删除和 App 卸载实际跨窗，运维验收保持 `PARTIAL`。
- **用量。** 11 月 17 日项目累计用量读回约 $0.000575，其中卷约 $0.000305。该读数低于 $1 操作预算，最终账单仍待平台结算。
