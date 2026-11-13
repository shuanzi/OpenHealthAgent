---
evidence_id: rm5-final-remote-window-2026-11-13
work_packages: [RM5]
checked_at: "2026-11-13"
code_baseline: 0a0402ea1bb304b106d9b2c423c9b90c572c1798
worktree_state: clean
environment: Railway Full Trial 新加坡独立合成环境、已签名实体 iPhone、Mac 原生 Keychain
data_class: synthetic
commands:
  - command: railway usage projects --json 与 workspace Compute 限额查询
    result: PASS
    exit_code: 0
  - command: railway ssh 只读核对实际部署 SHA、PID 1、卷身份及 SQLite
    result: PASS
    exit_code: 0
  - command: rm5_boundary_probe.py 以 HTTPS 复核三个控制信封
    result: PASS
    exit_code: 0
  - command: xcodebuild 首次真机测试与同产物的新会话重试
    result: FAIL
    exit_code: 65
  - command: xcodebuild 第三次执行 testRM5PhysicalHTTPSCore，xcresult 为 1 项通过
    result: PASS
    exit_code: 0
  - command: rm5_iphone_core.py snapshot-queued 读回实体 iPhone 的两批 Outbox
    result: PASS
    exit_code: 0
  - command: rm5_mac_evidence.py 只读核对本轮 SQLCipher 逐批审计
    result: PASS
    exit_code: 0
  - command: 签名 Mac worker 两次 once 并只读核对持久确定性结果
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 实体 iPhone 核心 C01–C06 通过。C07 的手机端分析结果查看仍未实现。
  - Railway 项目已软删除，最终账单和卷底层物理回收待平台确认。
  - sealed 变量可供 builds 和 deployments 使用。远端完整镜像层和无密钥构建待补验。
  - D01–D10 业务异常与恢复按用户要求后置。
---

# RM5 实体 iPhone HTTPS 合成补验

本轮仅使用合成数据，模型调用为零。审核提交为 `0a0402ea1bb304b106d9b2c423c9b90c572c1798`。目标为核对真机待上传状态、逐条入库审计和完整 XCTest 退出结果。11 月 12 日的功能结果和原始退出码保存在原记录中。 [前轮真机结果](rm5_iphone_https_normal.md)

## 核心业务功能

**实体 iPhone HTTPS 正常闭环 C01–C06 通过。** 同一会话的两批合成数据分别入库 1 条步数事实和 1 条 REM 睡眠事实，产生两条逐批提交审计及两个独立 worker 结果。原生 XCTest 退出 0，`xcresult` 为 1 项通过。手机入口的原报告仅覆盖自身步骤，保留后端 `NOT_RUN` 和 `core_business: PARTIAL`。本报告用同一会话的 Railway 与 Mac 独立读回完成汇总判定。

| 验收项 | 结果与可核对证据 |
| --- | --- |
| C01 配对与采集 | PASS。真机核对 Mac 配对指纹、生成自己的签名身份并输出公开登记。实际 relay 绑定核对后用一次性 upload HMAC 激活。独立 App 生成两批合成数据，Outbox 中原始批次、签名信封和 checkpoint 均读到。 |
| C02 HTTPS 与 A1 | PASS。真机对固定 Railway HTTPS origin 上传。手机收到 A1 后仍保留原两批，逐条散列与上传前一致，界面显示「云端已收件，等待 Mac」。队列卷上的两条手机信封均为 `queued`、未领取，散列匹配，密文保留，回执字段为 8192 字节全零占位。三个已撤销的控制批次单独计数，其他活动归属批次为零。此时 Mac SQLCipher 尚无业务入库，owner 与 worker 尚未启动。 |
| C03 Mac 入库 | PASS。独立 Mac owner 经已签名的 Keychain bridge 取用本机密钥，经 HTTPS 拉取并完成验签、解密和 SQLCipher 提交。启动后约 20 秒内观察到两批入库及 A2 已发布，此时间为观测上界。逐条核对设备、批次、正文、信封散列及 `commit_id`，各关联一条 `relay.batch.commit` 审计、一个 job 和对应回执。库版本 SQLCipher 4.20.0，连接配置为 FULL，实际库头为加密格式。 |
| C04 A2 与手机释放 | PASS。两条中转记录转为 `committed`，密文移除，A2 公钥签名和绑定读回通过，两个 `commit_id` 与本地审计逐条匹配。手机验签后两批均释放，Outbox 为零，界面显示「Mac 已入库」。此时两个 job 仍为 `queued`，分析尚未完成。 |
| C05 独立 worker | PASS。手机 A2 释放后才运行独立签名 worker。两次 `once` 均退出 0，持久结果协议为 `oha-local-analysis-v1`，每项 `processed_days=1`，context 和结果散列复算匹配，两个 job 均 `done`，有两条领取、两条完成审计。模型调用为零。 |
| C06 真机界面 | PASS。上传放行前实际页面「正在同步」显示「待上传：2」，与两批 Outbox 快照相符。A1 后显示「云端已收件，等待 Mac」且保留 2 批；A2 后显示「Mac 已入库」且计数为 0，实际 Outbox 为空。三阶段截图和状态来自同一实体会话。 |
| C07 查看处理结果 | 产品缺口。手机当前无结果查看入口或分析状态回传，仍显示「分析更新时间：暂不可用」。 |

| 真机入口尝试 | 观察结果 |
| --- | --- |
| 首次原生 XCTest | 设备已解锁，启用 automation mode 等待 60 秒后退出 65。未进入测试方法，也未记录任何 RM5 stage。独立 App 的本轮 scope 为空。 |
| 同固定产物的新 session 重试 | 同一启动条件下再次退出 65。未进入测试方法，未生成手机登记身份，无业务上传。独立 App 的本轮 scope 仍为空。 |
| 用户处理系统提示后，第三次运行同一产物 | 实际运行同一审核 SHA 和构建 ID，完成配对、待上传、A1、A2、清理阶段。原生 XCTest 退出 0。 |

开窗前实查了设备连接、签名及 profile。实体 XCTest 的 UI Automation 启动首次实跑发生在开窗后，前两次均停在设备自动化启动阶段。用户处理系统提示并确认 UI Automation 原先已开启后，第三次进入测试方法。超时的具体根因未独立确证。后续若需再开窗，可在创建资源前用既有 `configure --mode prepare --physical-prepare` 路径确认 XCTest 实际运行并清理合成 scope，采用保留域名且不激活上传。 [实体离线准备入口](../deployment/relay_iphone_native.md)

云队列取证脚本两次只读预检查分别在回执字段为空和全局行数的断言处退出 1。审核源码定义待领取回执为全零占位。全局行数第一次未读出。修正后按手机归属核对两批、真实占位和三组已撤销控制，另读回总数 5。未修改产品代码、数据库或业务配置。

## 安全门禁

| 门禁 | 已观察结果 |
| --- | --- |
| G01 | 开窗前已核对设备连接、App 和 runner 签名及设备 profile。Mac Aqua 会话中五种原生 Keychain 用途创建、读取与预检清理通过。签名沙箱验证产品读取自己的 worker key，读取 owner 仓库 key 和临时数据库、直接执行 owner helper 及通过 Launch Services 启动 helper 均被拒绝。正式 Mac 原生 scope 与 relay 配置的仓库、队列卷身份一致。正式库版本、FULL 连接配置和加密头另行实读。Mac 仓库密钥、解密和 A2 私钥留在本机。第三次运行由实体 iPhone 生成手机签名身份，Mac 核验了公开登记。 |
| G02 | 一次性初始化部署 `7743a255-4c32-4279-8bd1-f3da4f651e6e` 的仓库和 checkout SHA 匹配。日志记录 `RM5_VOLUME_INITIALIZED uid=10001 gid=10001`。初始化后移除 root UID、六个允许列表变量和启动覆盖，固定 SHA 恢复运行部署 `ad5dcb65-c345-43fc-8e93-c9a014e02f14`。实例 `70c08ccb-fbb1-4ccd-9ec0-eaf01d958bd6` 的 PID 1 为 `python -m health_server.relay_runtime`，UID/GID 10001，管理 SSH 进程 UID/GID 0。实际卷和 SQLite 队列身份匹配，目录 0700、数据库 0600、WAL、quick_check ok。构建日志与运行文件证实采用审核 Dockerfile 的 runtime 路径，容器无 validation、pytest 或 Mac runtime。源分支触发器为空。实际手机登记后只替换 sealed `OHA_RELAY_CONFIG`，同审核 SHA 显式部署 `16087773-dc2b-4550-b503-b521679ad23b`。实例 `0678a62b-8efe-43f6-8802-d868d1a4b879` 复核实际绑定、原 consumer、原队列身份、三个已撤销探针、进程 UID/GID 和 `/healthz` 均匹配。 |
| G03 | 私网探针部署 `9f5b9177-4534-448e-bfc8-4406c4504511` 通过 22 项。按平台时间，私网通过记录为 21:25:28，HTTPS 域名于 21:27:41 创建。公网 HTTPS 通过 19 项。两侧使用预检 relay 部署 `ad5dcb65-c345-43fc-8e93-c9a014e02f14` 的同一实例 `70c08ccb-fbb1-4ccd-9ec0-eaf01d958bd6`、同一配置和卷，读回同三条控制信封的 ID 与散列。三个归属均可读自己的信封，另两个归属读原信封均为固定 404，原归属末次读回仍为 200。两侧还验证 healthz、HMAC、即时重放、过期时间戳、upload 不能领取及未注册路由拒绝。公网探针由本机发起。relay 实例的 19 条 HTTPS 边缘日志与该结果一致，本机与 relay 的时间差界限为 −0.961 至 +2.471 秒。三个探针 upload 凭据和配对均撤销并读回，控制信封的领取候选数为零。探针退出后移除 sealed 输入并回读变量为空。 |
| G04 | 实体 iPhone 两批均在 A1 后留存，收到有效 A2 后释放。坏签名、错绑定及非有效回执的门禁引用[修复包 C 的本地证据](relay_mac_review_c.md)。 |
| G05 | 使用五个去重的本轮合成 HMAC 值，扫描初始化、预检 relay、probe 及手机 relay 的八个可见 build/runtime 日志流，精确值命中为零。两个 sealed 配置键在普通 rendered/unrendered 查询均显示 null，运行容器能解析实际配置。Mac owner 与两次 worker 的 stdout/stderr 均为空，正式库头与连接加密配置已核对，正式库及 WAL 的正文哨兵扫描未执行。 |

Railway 的 sealed 配置仍可提供给 builds 和 deployments。可见日志和文件检查覆盖上述流与运行容器。正式私有镜像 digest、远端完整镜像层、平台内部保留和无密钥构建证据仍待补验。 [Railway sealed 变量](https://docs.railway.com/variables#sealed-variables)

## 异常与恢复

D01–D10、首次解锁前及 Mac 睡眠按用户要求后置。初始化后的首次运行配置和预检身份更换属于本轮正常接入步骤。 [后置清单](../deployment/relay_core_acceptance.md#3-后置的异常与恢复)

## 运维、费用与清理

Railway 资源窗口于北京时间 2026-11-13 21:14:57 开始，按第一项资源写入前的保守时间记录。GitHub 安装在 21:13:26 完成。最迟于 2026-11-14 03:14:57 结束。若本轮实际用量达到约 $0.80，将启动提前回收。$1 为操作预算。初始 Full Trial 余额约 $4.7296、21 天、活动项目 1/2。账期用量列表包含已删除项目，项目配额以活动项目计。Compute hard limit 回读为 null。按 relay 0.5 vCPU/0.5 GB 运行 6 小时、probe 0.25 vCPU/0.25 GB 运行 1 小时、500 MB 卷运行 6 小时及 1 GB 出站估算约 $0.186，实际按占用计费。 [套餐费率](https://docs.railway.com/pricing/plans#resource-usage-pricing)

| 对象 | 本轮范围与当前回读 |
| --- | --- |
| Railway | 项目 `4ce1edfd-eb5f-4253-8372-0b34a714b2c7`，环境 `fa90be8a-3900-4c49-936b-45247e846bae`，两个服务和一个 500 MB 卷。移除正式 relay 与临时 probe 的部署记录后，两个服务均无当前部署。项目于 23:16:54.923 软删除，活动项目恢复为 1。项目及四个旧部署查询返回 `Project not found`，本轮域名 `/healthz` 返回 404。 |
| 用量 | 项目删除后于 23:17:35 独立回读累计约 $0.001212，资源窗口约 2 小时 2 分钟，未触及 $0.80 提前回收阈值。账期用量存在延迟，最终账单和卷底层物理回收待平台确认。 |
| 临时权限 | GitHub App 安装 `181594979` 仅选私有仓库 `shuanzi/OpenHealthAgent`。Railway Dashboard 能选中该仓库，CLI 仓库访问查询返回 `Not Authorized`，实际固定 SHA 构建成功。安装同一分钟的安全日志记录同一 App 的 OAuth create、destroy 和 regenerate，安装前的授权详情未知。结束时已卸载并读回已安装应用列表无 Railway App。随后撤销该 App 的当前用户授权，GitHub 返回撤销成功。临时 workspace SSH 公钥已删除并读回列表为空，本机对应钥匙和预检明文配置均移除。 |
| 端侧清理 | 实体 iPhone 原生 UI 已完成本轮清理，独立只读检查 App 合成目录及 App/runner 控制文件均为空。手机 Keychain 清理由原生 UI 报告，未独立枚举。用户确认原有 UI Automation 设置保留，开发者模式保持原设置。Mac owner 已停，loopback 监听和 worker 均无残留，本轮仓库、配置和临时文件已删除，五项 Keychain 均回读 `-25300`。 |
| 原 RW2 | 清理前后两项服务及 deployment ID 相同，均 `SUCCESS` 且各一实例。原 500 MB 卷 ID、挂载路径相同，暂存变更为空。 |

## 原始取证索引

以下文件保留在本机受限目录，仓库只记录脱敏摘要与散列。手机、Mac 和云读回的合成会话一致。截图保持原始 PNG，含设备状态栏，未提交到仓库。

| 证据文件 | SHA-256 |
| --- | --- |
| `queued-screen.png` 真机待上传 | `5b49b36e9bb4dfb33ede006e67a97c8e78e90ecd701e3917d11482fc1121cdd5` |
| `a1-screen.png` 真机 A1 留存 | `40cbc92841358d0e47b45c85c0b314e72916385c7a8573959bc81c2115d7337f` |
| `a2-screen.png` 真机 A2 入库 | `6969884a845d0a71b36f989340aea404e4526897dfe9f39a2aa6780ce55b5c04` |
| `queued.json` 真机待上传快照 | `8b50e9ff806f15722b481e9fd640a858c19cf7602c43c2f43ee0050141b8c6d9` |
| `a1-outbox.json` 真机 A1 后快照 | `99a37d0ede93b932a74452160285629f8ee90e4c21b1f9112a63c56d747d778a` |
| `a2-outbox.json` 真机 A2 后快照 | `206dddda1ef2325877e3faff8ec2ae48eacabe09ed699b82d4e8e6896056c5d1` |
| `xcode-exit.json` 第三次实际 XCTest | `81868a6e94ffc0178bf833deb1c9013d9fab4ee95ddb876a5e8ec4f1d26376d2` |
| `phone-queue-queued.json` 云队列 A1 | `4f5f6b885bc8c8fa5812cff592ad606eebe299784cbd78f0c12d470975bd3806` |
| `phone-queue-committed.json` 云队列 A2 | `6eab5601906e089d855e121febd01218f241aa0871985c2bf077174220a8484a` |
| `commit-audit.json` Mac 逐条入库审计 | `6180339cbe4895b957b5a20859610bf3dbe1cb7bf7919a0d97af8616c1aa754b` |
| `mac-cloud-correlation.json` 端到端关联 | `9f054f01f8a501ccdf47954bd479e61f01c6092ef43123cbf17c2a22c277f45f` |
| `mac-worker-result-contract.json` worker 结果 | `75552e8b139e51237976481b8a42e5a490615b875449c97b4e2224445e6b7919` |
| `cleanup-readback.json` 手机只读清理 | `1a04a8fa5be6fa8a986f6cf36d5821e06709426e574dc06a6452a28b0b81690e` |
| `mac-cleanup.json` Mac 清理 | `f55b755c93426ba7b5a4dc758405563f9887df1ef3ac9a3e8dd3514fcff56781` |
| `cleanup-api-ui-readback.json` Railway 与 GitHub 清理 | `2f6a298a23b3678cfdbccd2c8c2d22475d687cc601c47f7a29bf023491339202` |
| `usage-cleanup-after-project-delete-summary.json` 用量读回 | `e4899c09ad8da91f0c3b9a46a33175c20152a1940efecdc5047efa6a72a61ab5` |
