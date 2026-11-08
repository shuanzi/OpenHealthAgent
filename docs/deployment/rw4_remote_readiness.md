# RW4 Trial 私有源码构建与远端合成验收准备

> 本文件是暂停执行的旧四服务、两卷准备方案。用户已选择[密文中转＋Mac 本地处理](../decisions/0005-railway-ciphertext-relay-mac.md)，下一步转 [RM 工作包](../../mvp_task_package/post_p6/relay_mac/README.md)。以下账户快照、预算和配置是原范围记录，不能作为当前配额或新路线部署批准；不删除既有本地准备与证据。

2026-11-07。采用用户确认的 [Trial 源码构建例外](../decisions/0004-rw4-trial-source-build-exception.md)，只准备本轮合成验收。**本轮没有配置或部署 Railway；执行须待用户确认。** 当前进度见 [STATUS](../STATUS.md)，行为要求见[存储合同](../../contracts/post_p6_cloud_storage_security.md)。

## 1. 适用范围与构建来源

保持 shuanzi/OpenHealthAgent 私有，Railway 从最终审核提交构建，不公开源码或镜像。GitHub repository 与 Docker image 是不同服务来源；私有 registry 拉取的 Pro 条件不能套用到私有 GitHub 源码部署。仍需 Railway GitHub App 对此仓库的读取权限，若未具备，在执行阶段核实授权，不扩大到所有仓库。[来源类型](https://docs.railway.com/services#service-source)

正式目标仍是私有、固定 digest 的预构建镜像，构建环境不持有 DB key。本轮仅以一次性合成 key 接受 Railway 构建平台可取得 sealed 变量的例外，不能用于真实数据，也不能把指定源码提交当成指定镜像 digest。

四个服务必须固定同一完整审核 commit SHA。连接源码时使用 connect-service-source 的 repo=shuanzi/OpenHealthAgent、commitSha=<审核后的完整 SHA>，在指定 environment 中 staged=true；该接口声明 pin 后分支 push 不再触发部署。先核对 staged source 和最终配置再 apply，部署后核对实际 commit、build/deployment ID。禁止不带 commitSha 的连接、Deploy Latest Commit 或自动 PR 环境；同时回读自动部署关闭状态。官方说明连接分支默认自动部署，不能只凭“选了 main”认定已固定。[自动部署](https://docs.railway.com/deployments/github-autodeploys#disable-automatic-deployments)

当前 main 与准备分支基线是 PR #16 的合并提交 23fad417135a8b1c59ed54ab2a007336f2434764。本轮修改尚待提交审阅，**远端 SHA 暂不填写**，不能部署旧基线冒充本轮产物。

## 2. 执行前核对

| 条件 | 本次只读观测 / 下一次执行要求 |
| --- | --- |
| Git | PR #16 已合并；main 与 codex/rw4-remote-prep 已快进到 23fad41，保留本轮未提交内容 |
| 账户 | 2026-11-07 约 23:00（Asia/Shanghai）Plans 显示 Trial、剩余 $4.96 / 27 天，2 vCPU / 0.5 GB RAM 每服务；Usage 显示用量约 $0.04、原项目约 $0.0366、当前账单 $0；执行前重新读取，不沿用快照余额 |
| 现有资源 | 只发现原 openhealthagent 项目；synthetic 的 server/worker 均 SUCCESS、1 个 500 MB 卷，无待应用变更。本轮不修改这些资源 |
| 公布配额 | Trial 每项目最多 5 服务、3 卷，每卷 0.5 GB；本次 4 服务、2 卷符合公开数量限制。实际可创建项目数、剩余配额、网络限制、区域和资源上限仍须在创建前回读；不能用成功新建资源反推已预先核实 |
| 内存差异 | 官方套餐表列 Trial 1 GB，账号 Plans 显示 0.5 GB；按较小值设计，执行时记录实际可配置上限，不自动升级 |
| 平台控制 | 核实无自动备份/旧备份、tracing、自动 instrumentation、CDN、PR 环境与分支自动部署。Edge Rules 沿用暂缓；workspace hard limit 未回读到具体值，不宣称已配置，也不擅改影响 RW2 |

依据：[Trial 服务与网络限制](https://docs.railway.com/pricing/free-trial#what-resources-can-i-access-during-the-trial)、[卷配额](https://docs.railway.com/volumes/reference#volume-limits-per-project)、[套餐资源表](https://docs.railway.com/pricing/plans#default-plan-resources)。账户余额和数量配额不由连接器完整提供时，使用只读 Dashboard 核实并记录；无法核实的条件保留待办，不直接 apply。

## 3. 具体远端配置

新项目 openhealthagent-rw4-synthetic、新环境 synthetic-secure；区域首选现有可用的新加坡 asia-southeast1-eqsg3a，每服务 1 副本。仓库根为构建上下文，显式 Dockerfile 路径；不依赖 Railway 默认构建器推断、不使用 pre-deploy。配置只在新环境暂存，旧项目不动。

| 服务 | Dockerfile | 正常启动命令 | 卷 / 网络 | CPU / RAM 上限 |
| --- | --- | --- | --- | --- |
| health-server | deployment/railway/rw4-secure/Dockerfile | python -m health_server.railway_runtime | 新 rw4-warehouse 卷 0.5 GB → /data；仅 8080 映射 HTTPS，8787 仅私网 | 1 vCPU / 0.5 GB |
| health-worker | deployment/railway/health-worker/Dockerfile | node /app/bin/openclaw-health-worker.mjs --poll | 无卷、无公网，仅调用 server:8787 | 0.5 vCPU / 0.25 GB |
| rw3-sender | deployment/railway/rw3-private/Dockerfile | python /rw3/sender.py | 无卷、无公网；私网领取投递租约、发送及回报结果 | 0.25 vCPU / 0.125 GB |
| rw3-receiver | 同上 | python /rw3/receiver.py | 新 rw4-receipts 卷 0.5 GB → /data/db；8081 仅私网 | 0.25 vCPU / 0.125 GB |

Dockerfile 默认最终阶段是 runtime；validation 只通过显式 --target validation 用于本地测试。默认镜像须无 pytest、无本地验收脚本、无合成数据/凭据文件，常规 UID/GID=10001。独立 worker 不安装或调用云模型。三个镜像配方由四个服务分别构建，不能假定平台跨服务共享同一产物。

公共域名最后生成，只绑定 server:8080，所有服务均无 TCP proxy。server readiness=/healthz、timeout=60 秒；其余服务不配置公网 HTTP 探针，按私网连通、进程状态和链路计数验收。常规 restart=ON_FAILURE、最多 3 次；初始化阶段另用 NEVER。禁用 sleep；单实例卷服务按停旧进程再启新进程部署，overlap=0、draining=30 秒；实际卷挂载与锁行为另验收。

### 非秘密变量与凭据分配

| 服务 | 必要配置 |
| --- | --- |
| server | PORT=8080；HEALTH_SERVER_INTERNAL_PORT=8787；HEALTH_SERVER_ENV=test；HEALTH_SERVER_DEPLOYMENT_PROFILE=railway-secure-synthetic；HEALTH_SERVER_ENCRYPTION_MODE=sqlcipher；HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE=false；HEALTH_SERVER_DB_PATH=/data/db/health.db；HEALTH_SERVER_INBOX_DIR=/data/inbox；HEALTH_SERVER_WAREHOUSE_ID=<新 UUID> |
| server 凭据 | HEALTH_SERVER_DB_KEY=<一次性 32 字节随机数的 64 位小写 hex>，服务级 sealed；HEALTH_SERVER_ALLOWED_DEVICES=<仅合成设备的独立 HMAC key 映射>；HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN=<worker token>；RW3_READER_SHA256、RW3_DISPATCH_SHA256=<各自独立 token 的摘要>；RW3_READER_EXPIRES_AT=<本轮验收结束前有效的绝对 epoch> |
| worker | HEALTH_SERVER_TRANSPORT_PROFILE=railway-private；HEALTH_SERVER_BASE_URL=http://health-server.railway.internal:8787；HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN=<同一 worker token>；OPENCLAW_HEALTH_POLL_INTERVAL_MS=1000 |
| sender | RW3_DISPATCH_TOKEN=<dispatch token>；RW3_SIGNING_SECRET=<独立 Webhook key> |
| receiver | RW3_READER_TOKEN=<reader token>；RW3_SIGNING_SECRET=<同一 Webhook key>；RW4_METADATA_ONLY=1 |

所有 raw 凭据使用服务级 sealed，不放 shared variables，不复制 RW2 变量；DB key 仅 server 服务持有，包含其平台构建环境。源代码固定 server 私网地址与 rw3-receiver.railway.internal:8081，receiver 双栈监听。一次性凭据按用途独立生成，不进入 argv、Git、回执或日志；不设置任何模型凭据、URL 或模型任务。[sealed 变量](https://docs.railway.com/variables#sealed-variables)同时对 builds 和 deployments 可用，不能称为运行时独享。

## 4. 实施顺序与验收

1. 提交审阅本轮修改，固定完整 SHA；从该提交重跑本地构建/初始化/合成验收，记录源文件摘要。
2. 用户确认远端执行后，回读第 2 节条件与预算；建立新项目/环境的资源 ID allowlist，包含 4 服务、2 卷。先创建无源码的空服务；按固定 SHA 暂存源码和配置，避免连接可变分支即刻部署。
3. 分别完成 server 与 receiver 一次性初始化；此时无公网域名，worker/sender 尚未启动。核对生成文件和非 root 归属，恢复常规启动与 UID 后移除全部 RW4_INIT_* 临时变量；再启动后续服务。
4. 先私网检查，再生成唯一 server 公网域名；执行合法/非法签名、report/ack、私网投递与重试。无签名的同环境直连 8080 也必须拒绝，公网摘要/管理/投递路由保持 404。
5. 对固定 SHA 做 restart/redeploy，验证身份与事实保留、跨重启防重放、撤销审计、错/缺 key/错身份/空卷拒绝；失败测试前停止接收与派生任务，保留正确的一次性 key 以供本轮恢复检查，不能因失败创建替代库。
6. 验证 /healthz、合法签名及 T25：超过 30 秒的业务任务仍占并发名额，后台任务结束后释放；不开 Edge Rules，不以平台过滤替代 HMAC。
7. 扫描可见构建/运行日志和可取得产物，核对费用、备份及实际资源；缺少远端镜像层导出能力时写 NOT_OBSERVED，不把本地 image ID 当远端 digest。
8. 按第 8 节回收本轮 allowlist 资源，记录每步结果、保留窗口和仍未知的平台保留。分别给出以下三类结论，不给 RW4 整包提前标 PASS。

| 验收类别 | 证据与通过条件 | 不能据此推断 |
| --- | --- | --- |
| 功能链路 | 公网合成上传 202；report/ack/私网 delivered/receipt 各符合预期；重试去重、私网摘要和正常探针；T25 跨超时占额及释放 | 实际 iPhone 或真实 HealthKit 已通过 |
| 数据保护行为 | SQLCipher 真实 driver、错 key 拒绝；重启保留身份/事实/防重放/撤销与审计；Inbox 无健康正文、receiver Markdown 留存 0；受控权限、删除及失败恢复 | 平台所有底层副本已物理擦除 |
| 构建隔离与限制 | 固定 SHA、自动部署关闭、默认 runtime；可见日志/配置/各层哨兵结果分别记录；本地与远端产物分开 | 平台构建系统从未取得 sealed key；正式无密钥构建目标已满足 |

本轮例外下，正式无密钥构建目标仍为未满足。平台内部日志/缓存/历史变量保留、无法取得的远端镜像层继续待核实；签名 iPhone 和 RW6 真实数据也保留独立门槛。

## 5. 一次性卷初始化

[初始化工具](../../deployment/railway/rw4-secure/init_volume.py)在两个运行镜像内均为 /opt/rw4/init_volume.py。不改旧 RW2 初始化脚本；新工具只用于固定名称的新项目/环境与匹配角色。

初始化暂设 RAILWAY_RUN_UID=0、restart=NEVER、无 healthcheck/公网；start command=python /opt/rw4/init_volume.py。卷必须在运行时实际挂载，不能使用没有卷的 pre-deploy。[平台限制](https://docs.railway.com/deployments/pre-deploy-command)

先从平台回读本次资源 ID，再设置非秘密的 RW4_INIT_EXPECTED_PROJECT_ID、RW4_INIT_EXPECTED_ENVIRONMENT_ID、RW4_INIT_EXPECTED_SERVICE_ID、RW4_INIT_EXPECTED_VOLUME_ID，逐项匹配 Railway 注入值。server 另设 RW4_INIT_ROLE=server、RW4_INIT_EXPECTED_WAREHOUSE_ID=<与 HEALTH_SERVER_WAREHOUSE_ID 相同的新 UUID>；receiver 为 RW4_INIT_ROLE=receiver，且不允许 DB key。

工具检查 /proc/self/mountinfo、挂载根非 symlink、无嵌套挂载、root:root 与 0700/0755 权限。server 只接受空根或空 db/inbox，receiver 只接受空挂载根；验证所有条目后才调整明确目录为 10001:10001/0700。随后 umask=0077，清空附属组并不可逆地降权，再执行与 storage_admin provision 相同的建库函数或 receiver 元数据建表；成功退出，不监听端口、不启动业务。错误只返回固定脱敏信息。

旧库、重复初始化、错误身份、unknown 文件、symlink、只读/缺挂载、lost+found 都应拒绝；禁止为了通过测试递归 chown、删除平台目录或放宽 allowlist。若实际新卷存在 lost+found，记录布局并停止初始化，另行设计并验证适配。本地 root 挂载模拟不等于 Railway 实际卷验证。

成功后改为 RAILWAY_RUN_UID=10001 与第 3 节常规启动；一次性命令和 RW4_INIT_* 全部移除。失败半成品不自动覆盖，保留现场只读检查后按本轮 allowlist 回收并使用新卷/新 UUID；不自动改 key 重开旧库。

## 6. 构建哨兵检查与证据限制

本地入口：make rw4-remote-images、make rw4-init-check、make rw4-build-isolation-check、make rw4-storage-tests、make rw4-local-check。测试运行镜像使用默认 build，validation 仅为显式专项入口；不公开镜像，不调用 Railway。

扫描器在临时构建上下文放入一次性合成凭据文件，并通过未声明的 build-arg 环境值模拟平台可提供密钥；Dockerfile 本身不声明或读取密钥 ARG/ENV。构建 stdout/stderr、image inspect、history 和 docker save 导出的每个文件层均检查原值、base64 与 hex 表示，逐层扫描包含后来被删除文件；正控制验证扫描器确实能发现哨兵。检测失败只输出固定错误，不输出哨兵内容。临时上下文、导出包与专用扫描镜像结束即清理。

不为清理测试而执行影响其他项目的全局 BuildKit prune；本地缓存可能保留失败构建的合成哨兵层或构建元数据，扫描镜像移除不等于缓存擦除。因此哨兵不复用为仓库 key，正式流水线仍不得持有真实 key。

本地出现过父目录重新包含造成凭据文件进入层的问题；三个构建上下文现采用逐级目录排除及明确文件白名单，修复结果以本轮验收报告为准。普通业务镜像不含本地 root 测试脚本或测试凭据。

远端复核使用本轮一次性测试 key 作为哨兵，仅在内存比较可见日志和可取得产物，不为检查而增加输出 env 的代码。Dockerfile 不使用变量只减少进入构建步骤/镜像的机会，不是平台没有获取值的证明。三类证据按第 4 节分开记录，观察不到即保留缺口。

## 7. 用量预算与停机条件

保持 Trial，不新增订阅。首次运行窗口最多 6 小时；上述四服务合计上限 2 vCPU / 1 GB RAM、两卷共 1 GB。按公开每分钟 CPU $0.000463、RAM $0.000231、卷 $0.000003472222 估算，持续满额 360 分钟约 $0.418，加出口流量 $0.05/GB；预计本轮控制在 $1 用量预算内，从 Trial 余额抵扣。官方当前说明服务构建免费，构建时长/排队限制仍需执行前核实。[计费](https://docs.railway.com/pricing/plans#resource-usage-pricing)

$1 是本次操作预算，不是已设置的项目 hard limit，不保证平台计费读数实时更新。确认后每个部署阶段及运行中不超过 30 分钟核对新增项目用量；接近 $0.80 或窗口到期即停止新增测试并进入排空/回收，$1 为停止继续工作的上限；预算包含失败重试，不能自动扩大。执行前余额须至少覆盖预算及原 RW2 同期用量，否则暂停。不给 workspace 设置可能停止原 RW2 的全局 hard limit；不升级或充值。[费用控制](https://docs.railway.com/pricing/cost-control)

## 8. 资源清理范围

确认执行时一并确认本次合成资源回收。先记录创建时返回的 ID，清理严格按该 allowlist，不按名称批量匹配。

1. 停止公网新请求、worker 与 sender，排空在途任务；在 server 仍可进行受控操作时撤销本轮 device/worker/reader/dispatch 凭据并核对脱敏审计，轮换或移除 Webhook key，随后停止全部挂载进程。
2. 以正确仓库 UUID 获得独占锁，执行应用受控删除 DB/WAL/SHM/journal/Inbox；receiver 独立卷中的 receipts.db 及其 SQLite sidecar 随收件卷回收。删除回执只记录计数和 ID，不保存 key/正文。
3. 删除本轮唯一公共域名、4 个服务及其运行/初始化变量、2 个卷和实际发现的本轮备份；清理该新环境/空项目、临时访问凭据或登记的 SSH 公钥。若为了 GitHub 接入新增临时授权，仅移除本轮新增且不影响其他项目的范围。
4. 本机清理本轮一次性 key、临时上下文、导出包、临时卷/容器及临时哨兵镜像。源码、审阅提交、脱敏证据与普通本地构建镜像保留。

不清理原 openhealthagent / synthetic 的服务、卷、域名、凭据或预算设置；不修改全局 GitHub 仓库可见性和已有共享授权。卷删除存在最长 48 小时可恢复窗口，记录删除提交时间与平台后续状态，不能将回收 API 成功写成立即物理擦除。[卷保留](https://docs.railway.com/volumes/reference#deletion-and-restoration) 平台历史部署变量、构建缓存/内部日志及底层副本的不可观察保留继续标未知。
