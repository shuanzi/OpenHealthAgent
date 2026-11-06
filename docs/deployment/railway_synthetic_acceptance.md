---
evidence_id: rw2-remote-synthetic-2026-11-06
work_packages: [RW2]
checked_at: '2026-11-06T22:35:16+08:00'
code_baseline: 0831905372d06981c6e36f8dfe1b271712498864
worktree_state: dirty
change_manifest: docs/evidence/rw2_manifest.json
environment: Railway Trial，新加坡，synthetic 环境，单副本双入口 server、独立 worker 和 server 专用卷
data_class: 仓库合成 fixture、随机批次和合成设备凭据，确定性 worker，零模型调用
commands:
  - {command: 'python scripts/railway_slot_probe.py <run-uuid>', result: PASS, exit_code: 0}
  - {command: 'python scripts/railway_slot_probe.py baseline', result: PASS, exit_code: 0}
  - {command: 'python -m pytest -q scripts/test_railway_synthetic_check.py services/health-server/tests/test_railway.py', result: PASS, exit_code: 0}
  - {command: 'make docs-check', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 适用范围为 Internal Alpha 合成环境。验收没有使用真实设备健康数据。
  - 48 秒受控延迟用于验证并发行为。源站计数、平台内存采样和公网耗时分开记录。
  - Edge 内部排队、全租户出站流量、客户端在各提交窗口主动断开的全部情况未覆盖。
---

# RW2 合成部署验收记录

**RW2 远端合成验收通过。** 4 个签名上传超过 30 秒后均收到 503。在途任务继续占用全部 4 个名额，第 5 个签名请求收到 429。4 个任务完成后名额归零，新请求成功。确定性 worker 已消费这批事件，服务已恢复常规运行。规则、参数与判定口径见[合成运行合同](../../contracts/post_p6_railway_synthetic.md#http-和鉴权)。

## 部署前核实 · 2026-11-06

| 项目 | 已取得的证据 |
| --- | --- |
| 发布候选 | 固定源码提交为 `0831905372d06981c6e36f8dfe1b271712498864`。其 Git tree 与 PR #12 中通过 RW1 的 `e238137` 相同。从合并提交逐项读取 [RW1 清单](../evidence/rw1_manifest.json) 中 43 个文件，SHA-256 全部匹配。后续在两个服务分别核对实际部署来源。 |
| 账号范围 | Railway 连接器的 workspace 列表显示 1 个个人 workspace、0 个项目，独立的项目列表也为空。这是创建项目前的基线。 |
| 套餐与实际费用 | 已登录工作区的 Plans 页显示 Trial，剩余 28 天或 5.00 美元。Usage 页显示可用额度 5.00 美元，当前用量、已用额度和当前账单均为 0.00 美元。试用期在时间或额度先用尽时结束，随后转入 Free。[Railway 试用规则](https://docs.railway.com/pricing/free-trial) |
| 预算控制 | 当前 Trial 的 Usage 页未显示自定义 Compute 提醒、硬上限或设置入口。原方案的 10 美元提醒和 20 美元/月硬上限均高于试用余额，不能据此登记为已生效。用户已确认本轮只使用现有 5 美元试用金，保持 Trial。额度或时间不足时记录未测项并汇报。[平台成本控制](https://docs.railway.com/pricing/cost-control) |
| 服务资源 | Plans 页标示每服务 2 vCPU / 0.5 GB RAM；Usage 页列出套餐 1 GB RAM，未给出单服务有效限制。部署时回读 server、worker 的实际内存上限及独占卷容量，再对照 RW1 的本地结果。 |
| 本地驱动验证 | 测试向本机临时启动的公共 ASGI 应用发送真实 HTTP 请求，分别核对合成上传和查询的成功响应、401 拒绝、重放和路由隔离。最终数据库只产生一个批次。另测试目标限制及对重定向的拒绝。驱动的 10 项测试和原双入口的 8 项测试均通过。 |

按 [RW2 工作包](../../mvp_task_package/post_p6/railway/RW2_synthetic_deployment.md)继续时，按确认的预算边界创建独立的 `synthetic` 环境、两个服务和 server 独占卷。区域首选新加坡。服务首次启动前配置专用合成凭据。测试端须先核对目标域名、端口和部署来源，再使用对应设备凭据发送请求。仓库中不保存平台标识、真实域名或凭据。

## 远端实施 · 2026-11-06

已在个人 workspace 创建私有项目 `openhealthagent` 和独立环境 `synthetic`，关闭 PR 临时环境。server 与 worker 的有效配置均已回读，两个服务各用 1 个新加坡副本，Dockerfile 按服务选择。server 启用 `/healthz` 平台探针，超时 60 秒。平台回读的内存上限分别为 500,000,000 和 250,000,000 字节，后续结合远端峰值验证。两个服务的 tracing 和自动 instrumentation 均为关闭。

服务环境已分别注入合成运行参数和随机凭据。新加坡 `warehouse` 卷已生效，容量 500 MB，仅挂载到 server 的 `/data`。worker 无卷。

Railway 连接器无法读取私有源码仓库。已从固定提交提取 Dockerfile 及构建输入，server 共 20 个文件，worker 共 10 个文件，逐文件与 Git 内容核对。本机 Railway CLI 已登录，已通过项目列表核对目标项目。

首次启动实测卷根为 root:root、0755，UID 10001 无法写入，平台部署探针失败。按[一次性初始化脚本](../../scripts/railway_init_synthetic_volume.py)操作，只创建或接管卷内两个空的私有目录，随即放弃附属组并降至 UID/GID 10001。再次部署固定源码前将运行 UID 恢复为 10001，启动命令恢复为 `python -m health_server.railway_runtime`。远端核实应用进程的四个 UID 均为 10001，`db/` 与 `inbox/` 为 0700，数据库为 0600，均属 UID 10001。两个成功启动的 server 部署均通过平台探针。

部署后分别回读全部映射：server 有一个 Railway 域名指向 8080，worker 域名为零；两个服务的自定义域名和 TCP proxy 均为零。该 workspace 的新项目从创建起一直是 Trial，域名启用后，server 的 Edge Rules 面板明确显示当前套餐不提供规则，CDN 开关关闭。本轮可用及启用的自定义规则均为零。[Railway Edge Rules 文档](https://docs.railway.com/networking/edge-rules)

## 复现入口检查

只运行本机回归（临时 SQLite、合成 fixture，无需 Railway 账号）：

```sh
python -m pytest -q scripts/test_railway_synthetic_check.py
```

真实远端的两个入口分别运行。两侧各配一套临时设备凭据，通过受控环境注入 `RW2_DEVICE_ID` 和 `RW2_DEVICE_SECRET`；设备 ID 以 `rw2-` 开头，密钥至少 32 字节。先把对应设备加入 server 的合成 allowlist。每次检查提交一个新合成批次，只有刻意测试重放时才原样重发签名。

| 执行位置 | 命令及前提 |
| --- | --- |
| 外部客户端 → 公网 HTTPS | 将 `RW2_PUBLIC_HOST` 设为从目标 synthetic 服务回读的 Railway 生成域名，仅填主机名。运行 `RW2_PATH=public-https make railway-synthetic-check`。驱动使用系统信任的 TLS 证书，不跟随重定向。 |
| 同环境受控测试进程 → 私网 8080 | 在配有 Python、驱动和仓库 fixture 的测试进程中运行 `RW2_PATH=private-8080 make railway-synthetic-check`。使用平台注入的 `RAILWAY_ENVIRONMENT_NAME=synthetic`，通过精确私网 DNS 直连 server 的 8080。设备密钥仅交给测试进程。 |

命令只报告所选路径上的探针、路由和设备 HMAC 结果，不需要项目管理令牌或 worker token。公网和私网应分别记录结果与时间。有效 worker token 跨入口测试、拒绝请求无新增事实及 report/ack 另由受控进程核对。

## 远端结果 · 2026-11-06

| 场景 | 观测结果 |
| --- | --- |
| T02、T03、T20 · 挂载和就绪 | 不可写卷上的首发未通过平台探针。修复后平台部署探针成功，另从公网匿名 GET 得到 200。用短时 SQLite 独占锁令查询失败，公网 `/healthz` 与私网 `/readyz` 同时返回 503，公网响应带 `Cache-Control: no-store`。解锁后公网恢复 200，worker 容器经私网 DNS 的 8787 也返回 200。 |
| T04–T06、T16 · 公私网鉴权 | 在公网 HTTPS 和同环境直连 8080 分别得到签名上传 202、签名查询 200；两接口的缺签、错设备、错签、过期、篡改和原样重放均返回 401。私网测试期间逐次对照 15 个拒绝响应，批次和三张事实表行数均未增加。用正确 worker token 和伪造转发头访问 5 个内部业务路由，公网和私网 8080 都返回 404；私网 8787 上同组路由用错误 token 均为 401。4 种公网路径变体均为 404。 |
| T07–T09 · 重试、冲突、入站限制 | 跨重启使用新签名重试同批次返回 202，批次与事实行数相同。修改正文并重新签名返回 409。公网和私网对带鉴权头的超限正文及 chunked 上传返回 413；公网 4 个慢 body 均在约 15.3 秒收到 408，此时第 5 个请求返回 429。直连 8080 在慢请求期间仍可访问两端口探针。 |
| T10、T11 · 业务结果 | 首个公网批次经独立 worker 处理后，数据库中有 14 行日汇总、1 份 insight、2 个已消费事件。后续删除 fixture 留下 1 条删除标记，context 返回 partial，卷内有派生 Markdown。此前回滚后的快照为 8 个批次、8 份 insight、16 个 consumed、9 条 ack 审计、0 个 pending。 |
| T12、T13、T17 · worker 故障演练 | 将同一 worker 服务短时切换为无轮询进程，上传后观察到 2 个 pending。在 worker 容器用原业务函数提交 1 份报告，受控测试进程在 ack 前中断。此时有 7 份 insight、1 个 pending；恢复正常轮询后 insight 仍为 7，pending 降至 0，ack 审计增加 1。该演练覆盖中断恢复；没有单独测量生产轮询进程在每个 SIGTERM 窗口的停止延迟。 |
| T15、T23、T26 · 重启与回滚 | 在短时写锁下发起签名上传，对 UID 10001 的 server 发 SIGTERM 再释放锁。客户端收到 202；worker 侧独立观察两个入口从 `200/200` 到均不可连接，重部署后恢复 `200/200`。兼容版本 B 的进程带 `-B` 标记。通过 Railway 的 Rollback 操作返回版本 A，复核进程已去掉该标记，UID 为 10001，SQLite 完整性检查通过，schema 保持 v2，中断时的批次只有 1 行。业务源码相同，此演练覆盖运行配置回滚。 |
| T18、T19、T21 · 来源、日志和模型 | 两项服务通过 CLI 上传固定提交的最小输入。运行拓扑只有 server 和确定性 worker，配置未见模型 provider key。对可读的 build、deploy、HTTP、DNS、网络流日志分段抽查，未命中测试密钥、设备标识、fixture 标记或已知 provider 主机。本次业务链路模型调用为 0；受平台日志窗口及条数限制，未做全租户出站审计。 |
| T22 · 平台设置 | 唯一公网映射为 server 8080。两个服务的 tracing 和自动 instrumentation 关闭，server CDN 关闭。服务备份页明确 Trial 不能新建备份或自动计划。该新服务自创建起未配置自定义 Edge Rules，当前套餐也不提供此功能。条件性的启用规则回归不适用。 |
| T25 · 请求头 | 私网直连验证了 16 KiB 上限与约 15 秒的慢头期限。公网 17 KiB 请求头得到 502；三次在 17.1–17.8 秒补全小请求头，随后都得到 200。一次同步观测每 0.5 秒采样源站 8080 的已建立连接数，在慢头等待期间均为 0。原端到端 15 秒条件下判失败；依据随后确认的合成环境分段合同，请求头分项通过。 |
| T25 · 业务响应超时 | 四个上传在 30.36–30.56 秒收到 503，源站随后仍有 4 个任务、4 个名额被占用。源站记录任务结束、名额归零，公网签名查询恢复 200。逐时点记录见下文。 |

T01、T14、T24 的单元或容器证据见 [RW1 报告](railway_core_validation.md)。源站在途计数取自服务进程。Edge 自身的排队和内存指标不可见。T26 的在途写入、双入口关闭、重试已观测，客户端主动断开后每个提交窗口的行为未穷尽。

### 公网请求头的计时与归因

2026-11-06 在同一公网域名对照复测匿名 `GET /healthz`。普通请求从建立连接至读完响应共 0.47 秒；慢头请求建好 TLS 后持续发送 17.04 秒，补全后 0.09 秒读完响应。两次均返回 HTTP 200 和相同的就绪内容。后一个数包括网络往返，不能作为应用内部耗时。这条路由只检查就绪状态，不执行移动数据写入、报告生成或 worker 调用。

结合源站连接采样、直连硬期限和应用代码，等待发生在源站开始处理请求之前，符合 Edge 接收客户端慢头的行为。采样无法确定 Edge 内部的缓冲位置或超时值。Railway 公布合计 32 KB 的请求头限制和分钟级请求期限，未单列不完整请求头的断开时间。本轮按[合成运行合同](../../contracts/post_p6_railway_synthetic.md#http-和鉴权)接受该边界。[平台公网规格](https://docs.railway.com/networking/public-networking/specs-and-limits)

复现时从目标服务回读域名，设置 `RW2_PUBLIC_HOST` 并运行 `python3 scripts/railway_edge_header_probe.py`。脚本比较两次匿名请求，记录慢头持续时间和补全后的响应时间。退出 0 表示取得该对照；连接中断或就绪响应异常时退出 2，须另查原因。源站的 15 秒硬期限仍须通过直连测试验证。

### 业务超时后的并发名额

2026-11-06 22:31（北京时间），外部客户端通过现有 Railway HTTPS 域名发起 4 个独立的 HMAC 签名上传。临时启动的[源站探针](../../scripts/railway_slot_probe_runtime.py)仅对本轮 4 个批次的首次处理增加 48 秒等待，位置在 SQLite 提交之后、派生汇总之前。等待发生在处理请求的同步线程中，此时数据库写事务已结束。业务响应期限为 30 秒，并发上限为 4。源站直接读取准入组件的占用数和未结束任务数。

| 核对时点 | 公网客户端 | 源站、私网与持久化证据 |
| --- | --- | --- |
| 4 个任务进入 | 基线签名查询 200。发起上传后第 5.91 秒，额外的签名查询收到 429。 | 第 4 个任务进入后 0.08 秒，已进入 4、已返回 0、占用名额 4、未结束任务 4。 |
| 4 个响应已超时 | 4 个上传均收到应用的 503 拒绝响应，各耗时 30.44、30.38、30.56、30.36 秒。第 31.76 秒，下一次签名查询收到 429，公网健康探针为 200。 | 第 4 个任务进入后 34.22 秒，已返回 0，仍占用 4 个名额，未结束任务仍为 4。同一时段私网 8787 的就绪探针返回 200。 |
| 后台任务结束 | 客户端第 48.17 秒仍收到 429，第 50.27 秒取得首个 200 和匹配该合成设备的同步回执。4 个原批次分别用新签名重试，均收到匹配的 202 回执。 | 第 4 个任务进入后 48.79 秒，4 个延迟调用均已返回，占用名额和未结束任务均为 0。按本轮批次查得 accepted 4、consumed 8/8，4 个日更新事件各有匹配的活跃报告和 ack 审计。 |

客户端时间以驱动开始为零点，每次上传耗时按该请求单独计算。源站时间以第 4 个任务进入等待为零点。429 期间每隔约 1.5 秒才发起一次恢复查询，低于每秒 5 个的限速。结合源站计数，可以把拒绝归因于并发名额已满。覆盖本轮的一小时窗口中，Railway 对 server 每分钟采样一次，61 个样本的最高内存读数为 74.5 MB。

**复现及恢复。** 仅在已核实的 synthetic 服务上，从上述固定提交的 20 个 server 输入构建。生成一个新 UUID，将源站探针作为一次性 Python 启动命令并传入该 UUID。它在 UID 10001 下核验项目、环境、服务、合成配置及响应期限。确认日志出现 `T25 armed` 后，按前述公网驱动方式注入目标域名和合成设备凭据，执行 [`python scripts/railway_slot_probe.py <run-uuid>`](../../scripts/railway_slot_probe.py)。对照公网回执与源站的 `retained`、`released`、`warehouse` 三条计数。本轮没有新增路由或登记 SSH key。

取证后恢复 `python -m health_server.railway_runtime`，用同一组固定输入重新部署。平台部署探针通过，常规 server 和 worker 均为 `SUCCESS`，临时部署已移除，环境没有待应用变更。用驱动的 `baseline` 模式再次核对，公网探针和签名同步查询均返回 200。新增的验收脚本和记录已列入[本轮文件清单](../evidence/rw2_manifest.json)。本轮止于 RW2，RW3 暂缓。

### 费用、保留与访问回收

21:06（北京时间）Trial workspace 的 Usage API 返回本期资源用量约 **0.000573 美元**。这是一次账期读数，计量可能延后。验收时采样的 server、worker 内存峰值分别约 86 MB、82 MB；一次运行中读数约 48 MB、35 MB。若长期保持这次内存读数，按 10 美元/GB·月估算，内存约 **0.83 美元/月**，另计 CPU、卷和出站流量。整个首轮仍限现有 5 美元试用金。[资源计价](https://docs.railway.com/pricing)

两个服务和原卷保留用于复核。若后续决定停止，先停止 worker，再停止 server 并核实两个服务离线，保留卷供复测；卷保留期间仍应核对用量。此次新建的临时 workspace SSH key 已撤销，重新列举登记数为 0，本机临时密钥对与链接已清除。后续工作包等待确认。

工作包总体状态以 [STATUS](../STATUS.md) 为准。
