# Railway 手机结果回程远端合成验收计划

2026-11-15，准备基线为 `origin/main@689b91c24c49b18f0536d0335b45b9f1a7fbd6fa`（PR #42）。用户已授权本地准备、PR 审查合并和预检通过后开窗。以下为执行计划，固定运行版本与结果见[本轮远端验收](../evidence/phone_results_railway_window.md)。只用合成数据和一次性测试密钥，模型调用为零。计划覆盖 [C07](relay_core_acceptance.md) 的实体 iPhone Railway HTTPS 正常结果闭环、必要的双入口门禁和回收。协议与产品范围沿用[中转合同](../../contracts/post_p6_ciphertext_relay.md#8-手机处理结果回程)及[结果工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)。

历史 RM5 远端窗口通过 C01–C06，当时的版本未包含结果回程。历史实体 iPhone 局域网窗口以 `ebf3aa1` 验证两批 A1/A2、结果查看及 Mac 停止后首次取回。PR #42 最后的容器与手机缓存补丁另有本地证据。本计划形成时，Railway 结果回程为 `NOT_RUN`。各项历史结果保留原版本和范围。[原 RM5 远端证据](../evidence/rm5_final_remote_window.md) · [实体局域网证据](../evidence/phone_results_lan_normal.md) · [PR #42 续验](../evidence/phone_results_pr42_review.md)

## 开窗前的最小条件

| 条件 | 可核对的产物 |
| --- | --- |
| 有线免手输入口 | 当前 `physical-results --expected-origin` 可校验指定 DNS HTTPS origin，USB online 在 Mac 脚本和 XCTest 中均限 LAN。已在验收工具补显式 Railway 路径，仅放行本轮已核对的精确 Railway 生成域名和隔离签名 Debug 真机。沿用有线校验、同一签名 build/session/登记指纹、唯一合成配对与匹配的本机私有配置、一次性 HPKE 及原生 Keychain 激活。Release 与离线哨兵入口保持原范围。本地正向与错域拒绝检查已通过，凭据明文留在受限的本机文件与手机原生配对流程内。本轮采用免手输路径，实际有线导入随远端真机联调取证。[现有真机入口](relay_iphone_native.md) |
| 远端结果探针与启动顺序 | 现有本地结果门禁会自行创建 relay 和 TLS listener，现有 RM5 远端探针只覆盖上行信封。已复用本地三组控制对象，提供有界的远端结果 POST/GET 与只读取证入口。预先分配本轮合成仓库和应用队列卷标识，供初始化和私网门禁使用。Mac 协调器接受预分配的 `--warehouse-id` 和 `--volume-id`，并在私网通过后使用实际 HTTPS origin 生成 v2 offer。逻辑卷标识与平台卷 ID 分开核对。验证从三组控制到单手机配对的切换，同一仓库、卷和结果 schema，不增加 runtime 测试 API。[本地门禁](../../scripts/phone_results_local_gate.py) · [现有远端探针](../../scripts/rm5_boundary_probe.py) · [Mac 会话入口](../../scripts/phone_results_mac_session.py) |
| 固定审核 SHA | 上述工具与探针经本地验证和审查，固定同一干净源码 SHA，核对默认镜像最终阶段为 `runtime`。同一版本的签名 iPhone 构建、profile、entitlement、Mac helper、独立 worker 及验收入口均记录来源。若补齐产生新提交，使用审核通过后的完整 SHA。 |
| 设备与 Mac 实际预检 | USB 真机已解锁、信任且亮屏，隔离合成 App scope 为空，实体 v2 离线 XCTest 实际进入测试并完成清理。Mac 在同一可用登录会话用签名 helper 验证原生 Keychain 临时存取/删除、原生 SQLCipher 和独立签名 worker 的访问边界。出现 `-25308` 或自动化未进入测试时，先恢复预检条件。设备预检与准备在计费窗口前完成。[真机预检](relay_iphone_native.md) · [Mac 预检](relay_core_acceptance.md) |
| 平台与权限 | 开窗前回读实际 Full Trial 能力、余额与到期时间、预算余量、活动项目/服务/卷/域名配额、新加坡区域、构建/运行限额及现有 workspace 用量限制。确认部署、停止和删除均有可用的授权路径。按新窗口批准范围处理 `shuanzi/OpenHealthAgent` 单私库的临时 Railway App 授权。只读查询不验证写权限，执行前明确可用的管理路径和现有 UI 的人工提交／回收路径。若需临时 SSH，只登记本轮公钥，明确权限覆盖 workspace，实际只访问本轮新服务，结束撤销。现有 RW2 的资源和权限保持原状。[RM5 平台复核](relay_remote_synthetic_plan.md#2-账号与平台核对) |

2026-11-15 12:40–12:41（北京时间）只读回查，个人 workspace 为已验证 Trial，剩 **$4.6585／19 天**，符合 Full Trial 的账号条件，公网和私网仍需实际验证。活动项目 **1／2**，原 RW2 两服务的最近部署为 SUCCESS，500 MB 卷仍挂在 `/data`，无待提交变更。实际配额为每项目 5 个服务、3 个卷、每卷最多 500 MB、2 个服务域名、Edge Rules 0、卷备份 0。每服务上限为 2 vCPU／1 GB、最多 2 副本，构建并发 3、软／硬时限 10／20 分钟、镜像上限 4 GB。Compute `usageLimit=null`。按实际账号配额判断，当前放得下拟定资源。开窗前重查，并核对新加坡区域仍可选。[Trial 条件](https://docs.railway.com/pricing/free-trial)

## 预检通过后的远端配置与顺序

复用 RM5 的资源数和卷初始化方案。新独立项目使用初始化器支持的 `openhealthagent-rm5-synthetic`，新环境 `synthetic`。以创建后回读的 ID 作为操作清单。配置为单副本 `relay`（上限 0.5 vCPU／0.5 GB）、挂在 `/data` 的一个 500 MB 新卷、独立临时 `rm5-probe`（上限 0.25 vCPU／0.25 GB，无域名和卷），以及一个 Railway 临时 HTTPS 域名转发到 relay `8080`。relay 使用 `relay-results-synthetic`，Mac 使用 `relay-mac-results-synthetic`。Mac 和手机均通过本轮精确 HTTPS origin 访问 relay，Mac owner 和 worker 走本机回环。HTTPS 使用系统信任，Edge Rules 沿用暂缓决定。[RM5 资源配置](relay_remote_synthetic_plan.md#3-拟执行资源与配置)

1. **固定来源与初始化。** Railway 仅从私有仓库构建固定审核 SHA，关闭分支自动部署及 PR 环境。用当前 runtime 镜像在新卷执行一次性无监听初始化，验证项目/环境/服务/平台卷 ID 和逻辑仓库/卷标识。随后恢复 UID/GID 10001、`/data/queue` 和 `GET /healthz`。回读实际 repo/SHA、部署/实例、运行 UID、命令、profile 和卷身份。来源、卷或权限不符即回收。源码构建仍是独立合成例外。用固定提交部署入口，回读实际构建和运行 SHA。sealed 变量可用于 builds 和 deployments，远端仅含测试 HMAC 和公开绑定。端侧解密、签名与 SQLCipher key 留在端侧。配置不含模型凭据，Mac 仅用确定性 worker，报告记录 `model_calls=0`。[固定提交 API](https://docs.railway.com/integrations/api/manage-services#deploy-a-service) · [卷初始化](relay_remote_synthetic_plan.md#一次性初始化与平台差异)
2. **私网先验，再开放 HTTPS。** 为原设备／代次、另一设备、另一代次三个控制归属各准备一条独立合成信封。先从同环境探针直连 `relay.railway.internal:8080`，验证 A2 前不可发布。对前两条信封完成有效 A2、首次结果 POST 及 GET。第三条只提交有效 A2，同归属 GET 结果返回 404。私网通过后创建域名，从本机 HTTPS 对第三条首次 POST 和 GET，再从两侧交叉 GET 三条有效结果。核对两侧引用同一预检运行实例、配置和卷，原字节、密文散列、签名 `expires_at` 与持久期限一致。

   两侧均验证匿名 `GET /healthz`、正确 HMAC、错误或缺失 HMAC、即时 nonce 重放、签名时间窗、错角色／跨归属、坏结果签名、路径和方法限制，以及结果响应的 `no-store`。控制结果与手机结果分开取证。探针只持三组独立 upload HMAC、独立预检 consumer HMAC 及已签控制密文和 A2，控制私钥留本机。私网后续只读调用仍计入原探针时长。

3. **切换到唯一手机归属。** 撤销三组控制配对及临时凭据，读回拒绝、控制结果密文已移除及控制批次不会进入 Mac。停掉 probe、移除密封输入。使用实际 HTTPS origin 生成规范 v2 offer，手机核对指纹并交回公开登记。同一仓库、卷及 schema 换入唯一手机配对与独立 consumer 凭据，回读最终实例的实际 SHA、卷、撤销记录和登记绑定，再放行 USB 激活。切换配置属于本轮搭建步骤，重部署恢复专项另列后置。
4. **实体 iPhone 两批正常闭环。** 每批先拍下非零待上传并读回 Outbox，再核对 Railway 持久 A1 与手机仍保留批次。随后启动本机 owner。用 SQLCipher 只读快照关联每批事实、入库审计、`commit_id` 和已发布的有效 A2。手机验签、保存最小查找锚点后释放对应批次，并显示已入库、等待处理结果。此后才启动独立签名 worker。Mac 关联实际完成 job、投影、完成时间、发布审计及 relay 已持久结果散列。在 iPhone 以 HTTPS 主动取件，观察本机验签、解密和显示。对照合成快照核验日期、步数、睡眠数值/暂无数据、单位、完成时间与同步状态。第二批等待期间保留第一份。第二份持久后先确认 owner 与 worker 退出、回环端口关闭、手机仅缓存第一份，再允许真机首次取回第二份。沿用两批夹具，依次核对 1234 步／睡眠暂无数据和 1234 步／睡眠 1 小时。物理 iPhone 实际零值显示单列 `NOT_RUN`，现有本地/模拟器证据保留。
5. **取证与回收。** 完整 XCTest、Mac 协调器和 worker 退出码、真机截图与 Outbox 计数、Mac 逐条审计及 relay 只读持久记录相互印证。对已获范围内的云端日志/运行文件与本地附件做合成哨兵和凭据扫描，保留脱敏摘要。先停新业务、取证、回收，再读回结果。项目全部撤除后记录费用，平台延迟单列。

门禁沿用 [G01–G05](relay_core_acceptance.md#2-必要安全门禁)。坏设备签名与伪造／错绑 A2 可引用同源码的聚焦证据，相关安全代码有变化时复验。任何必要门禁失败即停止放行。

报告分为核心功能、安全门禁、用户要求后置的异常与恢复、运维与清理。两批闭环和 C07 的实测证据齐备时，可报告本轮 Railway 正常结果业务通过。异常与恢复包括断网、重启／重部署、重复投递、回执丢失、租约、过期、容量、Mac 睡眠及 iPhone 首次解锁前。已完成历史证据保留，未跑项仍为 `NOT_RUN`。未满足全量条件的工作包保持 `PARTIAL`。可见日志和镜像配置/文件检查的结论以实际取证范围为限。平台构建隔离、正式私有固定 digest 镜像、物理回收和最终账单各自保留结论。

## 6 小时／$1 预算

本地补齐、签名与设备预检在开窗前完成。首项云资源写入前记下时间和用量基线，初始化、私网先验与 HTTPS 门禁、真机两批、失败重试及回收都计入同一 **6 小时／$1** 窗口。计划前 2 小时完成平台初始化和两侧门禁，接着约 2 小时取真机证据，预留最后 2 小时处理余量和回收。到开窗后 5 小时或预计费用接近 $0.80 时开始回收，以先到者为准。最迟在开窗后 6 小时结束。审批或设备迟迟未就绪时提前退出。

按 CPU $0.000463/vCPU/分钟、RAM $0.000231/GB/分钟、卷 $0.000003472222/GB/分钟、出站 $0.05/GB 估算。relay 0.5 vCPU／0.5 GB 开满 360 分钟、probe 0.25 vCPU／0.25 GB 累计 60 分钟、整个 0.5 GB 卷 360 分钟及 控制在 1 GB 的出站，合计约 **$0.19**。两批小流量预估 **$0.03–$0.10**，按实际占用扣除 Trial 额度。构建按官方普通服务现行免费口径估算，排队和构建耗时计入窗口。probe 累计运行上限为 60 分钟，整轮出站预算为 1 GB。实际费率与用量出账需再次读回。[Railway 用量定价](https://docs.railway.com/pricing/plans#resource-usage-pricing)

预留本轮 $1 及原 RW2 同期用量余量，沿用至少 $1.50 可用 Trial 余额的开窗线。每个阶段及运行中至多间隔 30 分钟核对本轮新增项目用量、实例状态和流量。按平台读数与本轮时长/资源限额估算中较高者判断。预计接近 $0.80、出站逼近 1 GB、已达预留清理时间、异常流量/重启、数据保护失败或审批失效时停止新增测试并回收。$1 为操作预算，平台计费与回收读回存在延迟，实际账单仍需结算确认。沿用现有 workspace 限制，若两项目合计可能触及该限制则不开窗。保持 Trial，无订阅升级、充值或按次扩大预算。[Railway 费用控制](https://docs.railway.com/pricing/cost-control)

## 清理范围

- **Railway**。按本轮实际 ID 清单停 relay 和 probe、移除当轮部署、域名、密封变量和临时凭据，删除一卷及独立项目。读回部署已停止、域名无后端、项目从活动清单移除、卷删除状态和本轮用量。停止或删除被拒时由获权操作者完成并读回。平台软删除、卷最终回收和最终账单分别记录。原 RW2 的服务、卷和配置以开窗前后读回为准。[卷删除语义](https://docs.railway.com/volumes/reference#deletion-and-restoration)
- **访问权限**。撤销仅为本轮新增的 GitHub App 单仓库访问及相应临时用户授权、Railway workspace SSH 公钥或管理 token，对应本机私钥/临时文件一并清除。回读既有安装和其他权限未受影响。
- **Mac 与 iPhone**。停止本轮 owner、worker 和 XCTest。删除本轮测试 SQLCipher 仓库、六项 Mac Keychain、一次性 HMAC、配对与探针材料、FIFO/guard 和临时目录，读回 `-25300`、端口关闭和文件清理。仅清除隔离 App 的本轮配对、Outbox、回执锚点、结果缓存、USB 交接与相关 Keychain scope，保留正式 App、其他数据及既有证书和权限。保留脱敏记录、核验散列和必要的清理待办。

## 已准备的执行入口

本轮先完成[本地准备验证](../evidence/phone_results_railway_preparation.md)，再用审查合并的干净候选跑设备和平台预检。以下命令只列本轮验收入口，固定提交部署、资源审批、撤销与停止按上面的实施顺序执行。

1. 在 Mac 的独立受限目录预分配两个 UUID，保留同一仓库和逻辑卷身份供初始化、控制探针与手机会话使用。

   ```bash
   PYTHONPATH=services/health-server:scripts python3 scripts/phone_results_remote_probe.py prepare \
     --directory "$RM5_CONTROL_DIR" --warehouse-id "$RM5_WAREHOUSE" --volume-id "$RM5_QUEUE_VOLUME"
   ```

   产物为 `relay-config.json`、`probe-plan.json`、`control-scope.json`。前两项各含控制 HMAC，只在本机受限文件和对应 Railway sealed 配置间交接。第三项含本轮管理用 ID 和散列，不含密钥。预检 consumer 独立于手机阶段的 consumer。一旦准备控制对象，仍以已记时间和工程配置上限管理窗口，失败不对原计划重播种。

2. 临时 probe 容器使用 `RM5_PROBE_CONFIG` sealed 输入，覆盖默认启动为 `python /app/phone_results_remote_probe.py run --phase private --origin http://relay.railway.internal:8080 --sealed-plan`。确认该私网名字映射到本轮 service。私网完成后，在 relay 运行容器用 [readback 脚本](../../scripts/phone_results_remote_readback.py)接收 `control-scope.json`（stdin），指定 `--phase private --reviewed-sha <审核SHA>`。脚本从 PID 1 核实身份与实际部署 SHA，使用运行 UID 只读队列。若管理 shell 为 root，脚本在核对 PID 1 后先降权。回读必须为 `PASS`，第三条已有 A2 且无结果，才开域名。
3. 对读回的本轮 HTTPS origin 运行公网阶段，随后以 `verify-private` 和 `verify-public` 两侧交叉读取。三个报告的最终结果散列需对应。relay 内以 `--phase complete` 再读队列，核对同实例、同卷、三条实际持久结果和期限。

   ```bash
   PYTHONPATH=services/health-server:scripts python3 scripts/phone_results_remote_probe.py run \
     --phase public --origin "$RM5_ORIGIN" < "$RM5_CONTROL_DIR/probe-plan.json"
   ```

4. 以 `control-scope.json` 的三个设备/代次、四个凭据为撤销清单，使用现有 `relay_admin --synthetic`，操作者身份须与卷所有者 10001 一致。用 `revoked-private`、`revoked-public` 和 readback `--phase revoked` 核对。清理 probe 及其 sealed 输入。Mac 协调器启动时传 `--origin "$RM5_ORIGIN" --warehouse-id "$RM5_WAREHOUSE" --volume-id "$RM5_QUEUE_VOLUME"`，以新的真实手机 v2 登记生成单手机配置。由 `phone_results_remote_readback.py --fingerprint-phone` 在 Mac 从该配置 stdin 得到不含密钥的绑定散列。用该散列作为 `--phone-config-sha256` 参数执行运行容器 readback `--phase switched`，通过才用 [Railway USB 真机入口](relay_iphone_native.md#railway-合成验收的-usb-密文导入)激活手机。
