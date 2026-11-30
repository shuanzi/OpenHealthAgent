# RM3 Mac 可信入库与独立 worker 运行说明

此入口只适用于合成数据和一次性密钥，模型调用为零。当前完成范围以 [STATUS](../STATUS.md) 和[验收记录](../evidence/rm3_processor.md)为准；本说明不授权 Railway 部署，也不覆盖真实数据或当前签名 iPhone。


2026-11-11 执行顺序调整：优先按[核心业务验收计划](relay_core_acceptance.md)运行正常流程；本文保留的前后台/重开、进程中断、断网、租约、过期/容量和睡眠等恢复复跑命令均为“用户要求后置”，本轮不执行。首次解锁前继续暂缓，历史证据不改写。正常核心结果与完整包 PARTIAL 分开，实体 iPhone HTTPS 为核心必测，当前仍不创建或部署 Railway。

## 运行组成

`health_server.mac_runtime` 是唯一 SQLCipher 写入者，同时运行主动拉取循环和 `127.0.0.1` 的任务 API。它先验证设备签名和绑定，再解密；事实、批次幂等、commit_id、待处理任务、回执材料及审计一起提交。另一个事务才签 A2，后续 worker 成败不会改变入库事实。

`MacKeychainBridge` 是可信 owner 的签名原生组件。Python owner 通过匿名管道请求密钥，不在 argv、env 或配置文件中传递秘密，不缓存跨操作的仓库 key/连接。桥接器保持 Data Protection Keychain、`WhenUnlockedThisDeviceOnly`、不同步、无文件回退。SQLCipher 使用 FULL/WAL、内存临时表；没有明文 Inbox 输出。

`MacSyntheticWorker` 是独立签名原生进程。它使用 App Sandbox、仅出站网络权限、关闭调试，并只拥有 worker Keychain 访问组。owner 的仓库、解密、回执和消费密钥显式写入另一个组；不能放入两者共享的隐式 application-ID 组。worker 只收到仓库 ID、worker key_id 和 loopback 地址，从自己的组读取 token；不获得 owner 配置、桥接器或数据库路径。[Apple Keychain 组说明](https://developer.apple.com/documentation/security/ksecattraccessgroup)、[App Sandbox](https://developer.apple.com/documentation/security/protecting-user-data-with-app-sandbox)

沙箱网络 entitlement 本身并非内核级 loopback 白名单；当前 worker 程序只接受 `http://127.0.0.1:<port>`，无模型、遥测或任意 URL 功能。不能仅凭 entitlement 可见宣布隔离通过：必须执行实际正向 token 和负向文件/密钥/helper 检查。

## 依赖与签名

使用原生 Darwin Python 3.12 和已验收的 SQLCipher 依赖，不用 Linux 容器替代。将 `deployment/local/relay-mac/runtime.lock` 安装到专用 venv；运行测试时再安装根 `requirements-dev.txt`。普通 `make test` 不收集依赖原生 SQLCipher 的 Mac 专项目录。

```bash
python3 -m pip install -r deployment/local/relay-mac/runtime.lock
PYTHONPATH=services/health-server python3 -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests
swift test --package-path packages/relay-security
```

签名使用已经授权的本机身份与 profile。执行前核实有效期、application ID、team 和所需访问组被 profile 允许；不创建或撤销证书。构建器从允许列表生成权限，不继承额外文件豁免或 application groups；拒绝 application ID 与 owner/worker 专用组碰撞。

```bash
python3 scripts/rm3_build_native.py \
  --signing-identity <已有身份的SHA1> \
  --entitlements <本机已有entitlements文件> \
  --profile <本机已有profile文件> \
  --output <新的空构建目录> --scratch <Swift构建目录>
```

产物包括 owner bridge、worker 和仅供验收的 `MacWorkerBoundaryProbe`。`build.json` 保存源码/可执行文件 hash 和本机公有标识；profile、签名身份、team、私钥和配置中的标识不提交仓库。执行验收前回读三个实际签名，检查 hash、访问组和 worker/probe 权限完全一致。

## 仓库与启动配置

常驻合成仓库使用 `~/Library/Application Support/OpenHealthAgent/synthetic-warehouses/<warehouse_id>/`，owner 目录 0700、DB 0600。不得放入 worker 的 `Library/Containers`、`Group Containers` 或应用包；配置会拒绝这些路径。仓库、桥接器和二进制路径确定后，必须按实际布局执行边界探针，不能把临时目录的拒绝结果外推为任意位置均安全。

owner JSON 只含公有配置，固定字段为 `profile=relay-mac-synthetic`、`synthetic_only=true`、`root`、`warehouse_id`、五种用途的 `key_ids`、`consumer_principal_id`、`relay_origin`、`helper`、`port` 和 `pairings`。公钥绑定沿用[中转合同](../../contracts/post_p6_ciphertext_relay.md)。本轮本机验收仅允许明确的 loopback HTTP；其他 origin 必须 HTTPS，拒绝路径、query、fragment、用户信息和跳转。

空目录必须显式执行 `python3 -m health_server.mac_admin --config <owner.json> init`。重复、半初始化、symlink、权限和仓库身份不符都拒绝，启动不会自动修复或重建仓库。受控撤销先停止 owner，再使用同一管理入口的 `revoke-device` 或 `revoke-credential`；撤销和脱敏审计同事务持久化。

启动代理只生成可审阅 plist，不安装、不 bootstrap，不修改用户现有 LaunchAgents：

```bash
python3 scripts/rm3_launch_agents.py \
  --python <专用venv的Python绝对路径> \
  --source <仓库的services/health-server绝对路径> \
  --owner-config <owner.json绝对路径> \
  --worker-executable <签名MacSyntheticWorker绝对路径> \
  --warehouse-id <合成仓库UUID> --worker-key-id <worker密钥UUID> \
  --port 18787 --output <新的plist目录>
```

owner/worker 均为 Aqua 登录用户代理，umask 077、异常退出限速重启。worker 参数不含密钥或 owner 配置。最小诊断为 loopback `GET /healthz` 的状态和 processor 固定枚举；它不证明数据库就绪。退出等待实际入库任务及 API 线程结束，再释放唯一 runtime 锁。

## 恢复与时间边界

每次仓库事务重新取得 key，提交前重新读取并比较。入库事务在最终 key 复查后再次检查租约。key 拒绝或变化时，事务尝试回滚并关闭连接。检查点与外部 Keychain 状态没有原子同步保证。consumer 撤销按上文先停 owner，再由管理命令持独占锁操作。每次 consumer 请求签名前都重新检查当前凭据和本地撤销记录。

对于仍有效的已验证租约，若该信封没有既有回执、未尝试 COMMIT，且回滚和连接关闭均成功，owner 对受保护密钥拒绝或可恢复的存储错误尝试一次 release。无法重新鉴权、发送或确认响应时，使用原到期回收，未提交的旧 claim 不跨拒绝恢复继续使用。已提交或提交结果不明时不提前释放，保留原去重和 A2 材料。仅收到与原信封绑定的有效隔离响应时，processor 报告 `quarantined`。worker 自己的 key 缺失或冲突只拒绝分析请求，不阻断 owner 领取和签发 A2。

出站请求的 DNS、连接、响应头和慢滴流正文共用 35 秒总期限；到期终止网络子进程并回收，随后才重试。禁用代理和重定向。claim 依据 relay HTTP Date 与 lease_until 计算剩余时间，减去请求耗时和舍入余量，再以本地经过时间复核，避免许可范围内的设备时钟偏差误判租约；缺失/错误 Date 拒绝本次 claim，不入库。

入库前和实际 commit 前都检查租约；进程暂停、网络故障或 Keychain 不可用后重新验证。任务/API 故障使用固定错误，不写 payload 或原始异常。GUI 锁屏不是 Keychain 拒绝的保证；进程 SIGSTOP/SIGCONT 只证明进程暂停恢复，不证明整机睡眠。实际睡眠/唤醒证据按验收记录单独列明。

## 本地处理结果复跑

结果能力使用全新的 `relay-mac-results-synthetic` SQLCipher 仓库和一次性原生 Keychain，保持原回环任务接口。owner 只发布已有 A2 且 job 已完成的密文；本地发布使用严格能力配对和联调专用 relay。以同一候选源码构建签名 helper、沙箱 worker 和 Swift 手机协议客户端，再按下列入口运行。

```bash
PYTHONPATH=services/health-server python3 scripts/phone_results_native_check.py \
  --native-build <本轮签名构建目录> --phone-binary <Swift手机协议客户端路径> \
  --report <新的本机结果JSON路径>
```

本入口分开核对入库、独立 worker 完成、结果签名及手机客户端读取、一次性归属清理。Swift 手机协议客户端提供本地协议证据；实体 iPhone 的离线准备与真实 HTTPS 结果查看按[结果工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)另记。

## 原生验收与清理

```bash
python3 scripts/rm3_native_pipeline.py \
  --native-build <本轮签名构建目录> \
  --data-parent "$HOME/Library/Application Support/OpenHealthAgent/synthetic-warehouses" \
  --report <新的本机结果JSON路径>
```

脚本创建独立临时 relay 与 Mac 仓库、随机 Keychain 项和公有配置；仅绑定 loopback。验收包括 A1 不入 Mac、真实 SecItem 缺失拒绝、A2 验签、独立 worker、进程恢复、加密文件与日志扫描。沙箱探针分别测试直接子进程和 Launch Services 启动路径；后者只使用公钥动作作正/负对照，不将私钥重定向到文件。

`--data-parent` 在指定部署父目录下新建本轮独占临时子目录并清理，不读取或覆盖已有仓库；省略时仅验证系统临时目录。签名构建也应使用将要运行的实际位置。门禁拒绝 `python -O` / `PYTHONOPTIMIZE`，避免跳过断言后误记 PASS。

每次创建 Keychain 项前先 fsync 本机恢复清单，内容只有 warehouse_id、用途、key_id 和 helper 路径。正常或失败退出均按该清单删除本轮项并核实 missing；若清理失败，保留清单并在结果中单列 `cleanup_pending`，不掩盖原始 OSStatus。强制终止后须先按该清单补清理，不删除其他 Keychain 项、用户仓库、证书或 profile。

2026-11-09 用户明确将睡眠期间拉取与恢复放到主要功能之后，本轮不再要求该人工动作；2026-11-11 起统一为“用户要求后置”，只在用户恢复该专项后补测，不能因此标记睡眠项通过。完整 RM3 验收另加 `--manual-sleep`：脚本先确认 A1 已入队并暂停本轮 owner，输出 `MANUAL_SLEEP_READY` 后，由操作者让 Mac 真实睡眠约 15 秒并唤醒解锁。只监听 `NSWorkspace.willSleepNotification` / `didWakeNotification`，同时核对 `mach_continuous_time` 与 `mach_absolute_time` 的经过时间差至少 5 秒；因此进程暂停或 GUI 锁屏本身不能满足这一项。脚本不发起睡眠、不改变电源设置、不自动解锁；唤醒后先确认四类 owner key 与 loopback relay 可用，再恢复同一个 owner PID并开始 300 秒入库计时；短暂网络错误继续轮询，永久鉴权失败直接拒绝。随后验证原信封 A2、单次事实和 worker 任务。观察器只存在于验收脚本，不随 owner/worker 运行。

结果先置 RUNNING，失败写 FAIL，不遗留旧 PASS。测试进程和临时数据库清理；本机签名构建、依赖 venv、结果和必要恢复清单保留供复跑。验收脚本不会部署 Railway、安装启动代理或解除电脑锁定。

## PD-S2A 本机桌面只读入口

此节适用 [ADR 0008](../decisions/0008-personal-daily-s2-mac-app-and-briefings.md) 的个人可信桌面范围；上文 RM3 合成验收的授权、停点和历史结论保持原范围。完整配置、安全门禁和十个查询路由见[桌面协议 v2](/contracts/local_desktop_read_v2.md)。本轮不启用模型，不修改手机协议。

在 owner runtime 停止后，用 Python 3.12 和已配置的 Keychain helper 签发独立配置；下列路径均为操作者指定的本机路径，不能使用 worker token 替代：

```bash
PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <owner.json> desktop-token issue --output <desktop-read.json>
PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <owner.json> desktop-token rotate --output <desktop-read.json>
PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <owner.json> desktop-token revoke
```

配置仅由原生 App 从权限 `0600` 的本机文件加载；不要将 token 复制到终端命令、query、日志或文档。默认 origin 为 `http://127.0.0.1:<owner.port>`，可显式传入相同 `--origin`。issue 通过同目录原子排他硬链接发布，不覆盖目标也不撤销既有活跃凭据；仅 rotate 使用 `os.replace` 替换本仓库桌面配置并撤销全部旧桌面凭据，revoke 撤销该用途全部凭据。owner 恢复后只在 loopback 监听；原有 `/healthz` 和 v1 worker 路由语义保持。

配置仅在 DB 确认提交且摘要刷新完成后发布。事务未开始或明确回滚时清理暂存，原文件和凭据状态不变，原有效 token 仍有效；已提交后刷新/发布失败，或 COMMIT 结果未知时，保留尚未发布的合法 `0600` 暂存并输出无敏感值恢复提示。结果未知不能当作已回滚，也不能推断旧 token 是否仍有效；已提交的 issue 保留旧活跃凭据，已提交的 rotate 则已撤销旧凭据。

普通提交后失败或本仓库原配置轮换中断，保持 owner 停止，可重新执行原目标路径的 `desktop-token rotate --output` 恢复。若 issue 提示“目标路径已被占用”，须保留现有文件不动，改用新的空闲输出路径执行 rotate，或先 revoke 后用新路径 issue；不要对已占用的胜方路径执行 rotate。暂存配置不要打印或上传；恢复成功后可按本机运维流程清除遗留暂存。完整四态与发布规则见桌面协议。

owner.json 可选 `signing_profile_paths`，键为 mac/ios、值为实际 profile 的绝对路径；未配置时读取 owner.json 旁的 `signing-profiles/mac.mobileprovision` 与 `ios.mobileprovision`。只读解析 ExpirationDate，失败展示 unknown/null，不使用历史报告的到期日期。

进程在正常 SQLCipher 访问时刷新活跃凭据摘要；DB 钥匙串锁定后，仅已缓存合法 desktop token 可取得 `status=200, processor_status=paused_key, database_ready=false`，其他数据页 503，错误 token 401。冷启动没有摘要缓存时拒绝认证，须恢复 Keychain 后重试。缓存不持久化，DB 密钥不缓存，也不回退到明文。

冷启动的暂停不会跳过 owner 绑定：解锁后首次仓库访问会串行补做 pairing、公钥、消费凭据与仓库一致性校验，冲突仍拒绝。桌面合法查询参数经专用 Mac HTTP 协议送入 v2 校验；旧 healthz/v1 与 Relay 的拒绝规则保持原样。

`docs/evidence/pd_s2a_backend_wire_samples.json` 是独立临时 SQLCipher 仓库生成的纯合成响应夹具，含空库、删除缺值、历史缺时区及 paused_key；无个人数据、凭据或生产路径，可供 Swift 解码回归。

桌面“全部已入库”模式省略 from/to：日表与明细按全库历史分页，趋势取该指标最近的已入库日期，睡眠默认最新归属日并列全库日期；具体 limit 和显式区间边界统一见桌面协议。
