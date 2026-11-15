# 实体 iPhone 原生正常链路验收入口

本入口使用 Apple XCTest、独立合成 App 与正常产品路径。主计划及业务判定见[核心验收清单](relay_core_acceptance.md)，当前结果见[本地验证记录](../evidence/rm5_iphone_native_entry.md)。不使用 Pinky、CLI 手机身份或 `--ui-test-state` 替代实体手机。本地准备和后续审查结果见验收记录；是否执行远端以 [STATUS](../STATUS.md) 与用户当前授权为准。

## 两种模式与证据边界

| 模式 | 执行动作 | 可以说明什么 |
| --- | --- | --- |
| `prepare` | 模拟器或 `--physical-prepare` 指定的签名真机使用保留域名 `https://rm5-synthetic.invalid`；真实 App 核对公开 offer 指纹、原生生成手机身份、导出公开 enrollment、输入公开哨兵、清理 | 原生 UI 编排可执行；不点击激活，不发送业务请求。不能证明实体 HTTPS、A1/A2 或 Mac/worker |
| `physical` | 只在实体 iPhone 执行；真实 HTTPS 激活与正常同步，等 A1 保留、Mac A2 后释放；host 分阶段发指令 | 手机侧正常流程；必须关联同批次的 relay 持久记录、Mac SQLCipher 和独立 worker 证据，才能宣布完整核心通过 |

仅使用 `local.openhealthagent.rm4synthetic.HealthBridge` 及对应 UITests runner。配置入口核对签名产品、真机 profile/有效期/目标设备和独立 Keychain group，递归检查已有合成目录，仅接受无文件或已知的空 outbox/relay-outbox/relay-checkpoints 目录；含文件、未知项或无法确认时拒绝，不自动删除旧数据。模拟器也必须签名，不能沿用仅适合 fixture UI 的 `CODE_SIGNING_ALLOWED=NO`。

测试的配对 offer 通过 runner 环境传入，仅含公开信息。常规路径由用户从本机 `0600` 的一次性文件读取上传 HMAC，直接输入手机原生 SecureField。独立合成 App 在本地局域网验收还可选择[USB 密文导入](#局域网合成验收的-usb-密文导入)。真实上传密钥明文不进入聊天、XCTest `typeText`、runner、argv、环境、日志或剪贴板。真机 SecureField 的键入活动可能记录字符前缀；指定的 USB 入口仅由 App 解密。配对身份私钥继续由手机原生 Keychain 保存；系统隐私、Face ID 或开发者弹窗需按本轮设备授权处理。

用户输入完整值后通知操作员，操作员才发送无秘密的 `submit` 命令。保存按钮在第一个字符输入后就可能启用，不能将 `enabled` 当作输入完成信号。所有 runner 命令只含 session 与动作；runner 原子记录 `consumed_commands` 后移除文件。若 `devicectl copy` 在文件已被消费删除后报告失败，主机必须回读同 session、同动作的消费回执，才认定已投递；不自动重发。

交接前核实登记开关开启；收到 `submit` 后，再核对当前公开 enrollment 与原 `prepared` 完全一致。等待期间不要点击“更新上传凭据登记”或修改配对文件；这些正常产品动作会使此前登记失效。若公开身份变化或开关关闭，入口记录无密的 `submission_blocked` 布尔诊断，停止提交并清理本轮 scope；这不算 HTTPS 已运行。身份一致时，有界等待原生保存按钮可用，再走正常激活。

生成的 `.xctestrun` 将 `SystemAttachmentLifetime` 设为 `keepNever`，不保留自动 UI 截图/录像；主动保留待上传、A1/A2 业务截图，控件文字活动仍可能保留。手动输入前先用公开哨兵核对实际结果包的附件清单。该设置描述附件保留策略，不宣称 Xcode 从未在运行中采集画面；含密钥输入过程的旧失败附件留在本机受控目录，撤销对应一次性凭据后清除，不提交仓库。

清理判定区分启动状态：已配对 App 删除成功会退出标签页并返回可用的合成欢迎页；原先未配对的草稿清理仍须看到明确完成提示。欢迎页本身不能证明草稿已删除。UI 结果与主机递归 `empty_scope` 回读分别保存，后验清理成功不能覆盖原始 XCTest 失败或未运行的业务阶段。

## 本地准备

由本轮审查流程选定完整 `RM5_REVIEWED_SHA`，在对应的干净工作区构建。入口核对指定 SHA 与源码 HEAD 一致，构建前后比对 App、测试、项目配置和本地 Swift 依赖源码摘要。每次使用新 DerivedData，构建前将一次性公开 UUID 写入独立 Debug App 的输入 plist，由 Xcode 生成并签名。签名后只读检查 App、runner、测试包及其可执行文件和 dylib，记录原始 `.xctestrun`、Xcode 与 SDK 版本。

`configure` 将同一 SHA、产物摘要、重写后的 `.xctestrun` 和目标设备绑定到 session。`run` 在启动前复核文件和签名，并保存实际退出码。XCTest 在准备手机身份前从运行中的 App 回读其签名 Bundle 内的构建 ID 与 session。构建 ID 不由启动环境提供。缺失或不匹配即停止；激活、提交凭据和首次上传放行前再次校验 session 与本地产物。签名配置、设备标识和完整产物留在本机受限目录，公开报告只保留 SHA、构建 ID、摘要和工具版本。这个链条用于核对本机运行证据，无法对同时被篡改的本机文件提供独立硬件证明。

```bash
python3 scripts/rm5_iphone_core.py build --reviewed-sha "$RM5_REVIEWED_SHA" \
  --simulator "$RM5_SIMULATOR" --output "$RM5_BUILD"

python3 scripts/rm5_iphone_core.py configure --mode prepare \
  --reviewed-sha "$RM5_REVIEWED_SHA" --build "$RM5_BUILD" \
  --device "$RM5_SIMULATOR" --output "$RM5_SESSION"
python3 scripts/rm5_iphone_core.py run --session "$RM5_SESSION"
```

在实体设备上做离线准备时，使用 iPhoneOS 签名产物并给 `configure --mode prepare` 增加 `--physical-prepare`；该选项仍检查 profile、目标设备和空 scope，保持 `.invalid` origin、不点击激活，`fetch` 通过 devicectl 读回。

`configure` 会删除旧 RM4/RM5 环境开关、fixture 参数及其他测试目标，只选择本次方法。用 `run` 执行，报告读取该入口记录的实际 Xcode 退出码。`fetch` 不覆盖已有记录，重复采样使用新文件名。

```bash
python3 scripts/rm5_iphone_core.py fetch --session "$RM5_SESSION" --output "$RM5_SESSION/status.json"
python3 scripts/rm5_iphone_core.py report --session "$RM5_SESSION" \
  --status "$RM5_SESSION/status.json"
python3 -m pytest -q scripts/test_rm5_iphone_build.py scripts/test_rm5_iphone_core.py
```

## v2 结果能力离线准备

按相同签名产物流程运行 `configure --mode prepare --result-prepare`。实体设备另加 `--physical-prepare` 并使用有效 iPhoneOS 签名。使用 `.invalid` origin 核对 v2 配对文件指纹、手机原生生成结果收件身份和导出的公开登记，再清理本轮合成 scope。离线入口只验证 v2 配对及清理，不点击激活，不进行业务请求。结果查看实际联网和实体 HTTPS 仍按[结果工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)验收。

## v2 结果在线取证入口

实体 HTTPS 进入 `configure --mode physical-results --offer "$RM5_MAC_OFFER" --expected-origin "$RM5_ORIGIN"`，另按原生入口传入同一审核 SHA 的签名产物和目标设备。要求经确认的 DNS HTTPS origin 对实体设备可达，使用系统默认信任。Mac 协调器使用 RFC 8785 规范字节生成 offer，host 配置拒绝普通 JSON 序列化的 offer。配对后按测试阶段分别运行两次 `snapshot-queued --output <本轮批次摘要> --local-locator <本机受限定位文件>`。Mac 协调入口 `scripts/phone_results_mac_session.py` 将每批关联到真实入库和持久结果，在第二份结果发布后验证 owner 与 worker 已停止，生成 `offline-result.json`。手机第二次主动取件先使用 `command --action read_second --result-evidence <该文件>`，结束时 `report --result-evidence <同一文件>` 核对结果投影与散列、手机未提前缓存第二份结果以及清理。运行范围与设备授权以 [STATUS](../STATUS.md) 为准。

### 局域网临时 HTTPS 验收

Mac 与 iPhone 使用同一受控局域网。手机只使用明确批准的 `https://<mac-host>.local:18443`。配置手机时同时传入 `--allow-lan-origin` 与精确的 `--expected-origin`，Mac 协调器使用 `--allow-lan-origin --local-relay-origin http://127.0.0.1:8080`。Mac 协调器发给手机的配对文件仍记录 HTTPS 地址。`scripts/phone_results_lan.py` 将同一个 relay 应用和队列分别绑定在 Mac 指定的局域网 IPv4 `18443` 与回环 `8080`。设备继续使用 URLSession 默认 TLS 校验。全程只使用合成数据和一次性测试密钥，零模型调用。

1. 使用 `phone_results_lan.py probe` 准备五分钟匿名连通性探针。iPhone Safari 必须在窗口内读取指定地址并显示本轮随机标记。探针仅响应单一路径，不包含证书、凭据或业务数据。结束后确认端口释放。探针只证明该次手机到 Mac 的局域网连通。
2. 手机连通性与 Mac Keychain 预检通过后，用 `prepare` 生成本轮约四小时的证书与仅含公根的描述文件。一次性 CA 只签发一张带指定 `.local` DNS SAN 的服务端证书，其私钥留在生成进程内。通过可信本地渠道交接描述文件，iPhone 用户核对本轮名称及证书指纹，手动安装并在「设置 → 通用 → 关于本机 → 证书信任设置」开启对应证书完全信任。首次本地网络访问提示和证书信任分别处理。Mac 测试客户端在进程内加载测试 CA。[Apple 证书信任说明](https://support.apple.com/en-us/102390)
3. 使用 `gate` 核对同一 relay 在两个入口对三组独立合成控制对象的读写、作用域和撤销。完成后关闭控制实例，再使用 `serve --relay-config <本轮私有配置>` 启动单手机业务队列。按本节的双批次流程取证，并以实体 App 实际通过默认 TLS 上传与取回结果为准。Mac、模拟器或探针成功各自单列。Railway 验收及业务异常与恢复测试仍保留原停点。
4. 收尾核对两侧监听停止、控制对象及单手机合成队列清理、临时服务端私钥和 Mac 描述文件已删除。请用户在 iPhone 手动移除本轮描述文件，并回读对应信任项已消失。证书到期时间和人工移除结果分别记录。[Apple 描述文件说明](https://support.apple.com/en-euro/guide/iphone/iph6c493b19/ios)

### Railway 合成验收的 USB 密文导入

适用于独立签名 Debug App、有线实体 iPhone 和本轮核对的精确 Railway 生成域名。使用 `configure --mode physical-results --expected-origin "$RM5_ORIGIN" --usb-credential railway`，沿用同一审核 SHA 的签名产物、设备及 offer 参数。远端入口拒绝 LAN 标志、显式端口、额外路径和其他域名。Mac 协调器使用预分配的仓库/逻辑卷 UUID 和同一 origin 生成规范 offer。在 relay 端完成运行身份、持久撤销和单手机绑定读回后，发原有 `activate`。

回读 `awaiting_credential` 后，执行 `command --session "$RM5_IOS_SESSION" --action submit --credential-file "$RM5_USB_KEY_FILE"`。凭据文件和 `relay-config.json`、`offer.json` 必须同在本轮 `0700` 目录，三个文件为 `0600`。宿主另外核对规范 offer 的原字节、精确 origin、已验签构建和唯一合成登记。Debug App 在准备临时接收身份与解密时都复核当前 offer 散列。输出仅包含有界状态，成功时报告 `synthetic_usb_credential=PASS`、`endpoint_scope=railway-https`。清理时读回手机交接密文文件、本机受限输入及本轮配对数据已移除。[执行顺序](relay_phone_results_remote_plan.md#已准备的执行入口)

### 局域网合成验收的 USB 密文导入

此入口仅用于独立签名 Debug 合成 App。实体结果验收在 `configure --mode physical-results --allow-lan-origin --expected-origin "$RM5_ORIGIN"` 增加 `--usb-credential online`，其余签名、设备及 offer 参数沿用原生入口。传输前由 `devicectl` 确认真机使用有线连接。普通配对、手工输入和 [Railway 独立合成验收](#railway-合成验收的-usb-密文导入)使用各自入口。

Mac 核对真机 `prepared` 的公开登记并将同一身份登记到 relay 后，发送原有 `activate`。回读 `awaiting_credential`，确认同一签名 build、session、登记及一次性接收公钥，再通过本机命令提交。`$RM5_USB_KEY_FILE` 指向本轮 Mac 协调器生成的 `phone-upload-key.txt`。它与 `relay-config.json` 同在 `0700` 目录，两文件均为 `0600`。工具核对配置中的唯一合成配对和上传身份，并比对同一凭据。

```bash
python3 scripts/rm5_iphone_core.py command --session "$RM5_SESSION" \
  --action submit --credential-file "$RM5_USB_KEY_FILE"
```

Mac 将密钥加密到手机本轮独立的内存 X25519 接收公钥，USB 只复制绑定 session、build、登记指纹和绝对到期时间的 HPKE 密文到 App 容器。runner 仅收到原有公开 `submit` 控制消息。App 在解密前移除密文文件，核对绑定与期限后将结果交给原生激活与 Keychain 路径。取消登记确认、离开配对页、受保护数据不可用或等待到期会废弃临时接收身份。结束时分别核对手机密文文件和本机密钥文件已移除。

模拟器离线预演使用 `configure --mode prepare --result-prepare --usb-credential offline`，在 `awaiting_credential` 后运行 `command --action submit`，不传凭据文件。该入口只使用公开哨兵，不激活配对或进行业务网络请求。

## 恢复远端窗口后的顺序

执行以下步骤前需先满足[部署前最小剩余条件](relay_core_acceptance.md#4-运维清理与最小剩余条件)。先完成固定 SHA、初始化、非 root 和必要公网门禁，再安排手机，不让手机持续等待平台排障。

1. 使用 `build --reviewed-sha "$RM5_REVIEWED_SHA" --signing-xcconfig "$RM5_SIGNING_XCCONFIG" --output "$RM5_BUILD"` 构建 iPhoneOS。xcconfig 权限为 `0600`，只包含团队、证书和 profile 等文字签名设置。独立 bundle ID 由工具固定。以 `configure --mode physical --reviewed-sha "$RM5_REVIEWED_SHA" --build "$RM5_BUILD" --offer <public-offer.json> --device <UDID> --output "$RM5_SESSION"` 核对 profile 和当前手机空 scope，再用 `run --session "$RM5_SESSION"` 启动 `testRM5PhysicalHTTPSCore`。模拟器结果只覆盖离线预演。
2. XCTest 核对可信 Mac offer 的指纹后，在手机生成签名身份并停在 `prepared`。`fetch` 从 runner 取回公开 enrollment。按[核心清单第 2–3 步](relay_core_acceptance.md#实体-iphone-正常链路执行清单恢复部署后)校验仓库/代次、公钥和各 ID，并配置 Mac 与 relay；不得使用 `PhoneSyntheticProbe` 的身份。该配置仍使用现有 config/admin 接口，不新增产品登记 API。
3. 完成双端登记后传递无秘密的 `command --session "$RM5_SESSION" --action activate`，只有 `prepared` 接受。回读到 `awaiting_credential` 后，请用户在 SecureField 完整输入本机一次性文件的值，先不点保存；用户确认输入完成后再发送 `command --action submit`。手机通过正常鉴权请求完成配对；如果正常 UI 保留此前删除后的暂停状态，先点“恢复同步”，再点正常同步。保持 owner/worker 尚未运行，以观察 A1 后 Outbox 保留。
4. 手机完成真实采集和 checkpoint 提交后，入口记录 `queued_observed`，截图非零“待上传”计数。按下节只读取回实际 Outbox，核对后发送 `upload`；此时 owner/worker 仍未运行。`fetch` 到 `a1_retained` 后，独立检查同批次密文已持久、Mac 尚未入库。启动正常 Mac owner；发 `command --action observe_a2`。命令只是允许观察，不伪造 A2 或 Mac 成功。手机正常轮询并验签，等 UI 显示“Mac 已入库”和未确认计数 0。
5. 回读 `a2_released`，运行下节 Mac 只读审计快照，与上传前的同批次散列逐项对应；另行核对 SQLCipher 事实/FULL 同步、A2 签名和 job=queued。再启动独立签名 worker，检查确定性结果、任务完成与审计。该 v1 流程只覆盖入库至后台处理。手机结果回程按[结果工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)验收。
6. 证据齐备后发 `command --action finish`，让原生 UI 清理本轮 scope。结束后 `fetch`、`report` 并再次只读确认手机目录为空、一次性命令文件不存在；端侧密钥、Mac scope、云资源与临时 GitHub 授权按本轮 allowlist 分别清理。

runner 控制命令等待有 600 秒上限；App 上传观察点从采集完成起最多等待 300 秒，之后不再放行。需要结束时发 `command --action abort`；中止/超时会让 XCTest 失败，清理另记。点击激活前记录 `https_started`；已经开始 HTTPS 但未观察到 A1 时记为 PARTIAL，而非 NOT_RUN。预演、跳过测试、仅清理成功或退出 0 但缺少业务阶段均不得产出业务 PASS；`phone_steps` 中 `OBSERVED` 仅表示收到阶段记录，未观察步骤保持 `NOT_RUN`。原生手机入口不证明 Mac/worker，因此报告保留整体验收 `PARTIAL`，由实际后端证据补齐 C03/C05。

在正常结束或异常停止后，检查 runner 当前 session 的无秘密命令文件已移除；上传密钥不经过 runner 或剪贴板，清理本机一次性文件；保留脱敏状态与构建证据。若测试进程被系统终止，自动 teardown 可能未执行，不能假定已清理；按本轮归属人工清理，不将此作为本轮恢复测试。

## 待上传与逐条审计取证

`physical` 入口只在 Debug、独立 bundle `local.openhealthagent.rm4synthetic.HealthBridge` 和规范 session UUID 同时匹配时启用观察点。正常采集完成后立即刷新真实 Outbox；暂停的是首次上传时序，不注入 batch、信封、计数或 A1/A2。自动触发与回执轮询在放行前不进入上传。页面主标题可为“正在同步”，截图中“待上传：N”必须为正数，不为截图伪造“待上传”主标题。Release 不编译该控制器；`configure --mode physical` 在设备操作前核对签名产物实际包含观察点，旧构建或 Release 会被拒绝。

观察到 `queued_observed` 后立即执行，避免超过 300 秒观察窗：

```bash
python3 scripts/rm5_iphone_core.py snapshot-queued --session "$RM5_SESSION" \
  --output "$RM5_SESSION/queued.json"
python3 scripts/rm5_iphone_core.py command --session "$RM5_SESSION" \
  --action upload --queued-evidence "$RM5_SESSION/queued.json"
```

快照只读本轮 App 的 Outbox：校验实际文件名/批次、设备签名和归属、checkpoint 已提交、尚未 A1/无回执及 UI 计数，按批次使用独立临时目的文件。导出的 JSON 只含会话、计数、布尔值及 batch/device/body/envelope 的散列，不保留原始正文或密钥。上传命令校验同一会话的完整证据记录后，先让 runner 等待 A1，再向 App 的 `Documents/rm5-<session>-upload.json` 写公开控制信号；两者都只包含 session/动作，不写业务目录或凭据。命令投递成功不代表上传成功，必须观察真实 A1。文件复制未完成时继续在原期限内等待读取；错会话、错动作或到期不释放。信号仅在本轮清理时移除，App 删除业务数据前先完成辅助信号清理。

Mac 正常入库并发布 A2 后，worker 启动前执行以下快照；使用安装了锁定 SQLCipher 依赖的本地环境：

```bash
python3 scripts/rm5_mac_evidence.py --owner-config "$RM5_OWNER_CONFIG" \
  --queued-evidence "$RM5_SESSION/queued.json" \
  --output "$RM5_SESSION/commit-audit.json"
```

该工具通过原生 Keychain 取 DB key，以 SQLCipher `mode=ro`、`query_only` 和读事务核对一致快照，不调用会登记身份的 `MacWarehouse` 构造器。每个 batch 必须关联一个 ingest、一个 job、至少一份回执材料和恰好一条 `relay.batch.commit` 审计；审计由 `resource_id=commit_id` 关联。额外核对手机的设备、批次、正文和信封散列，任意缺少、重复或不匹配均不能 PASS。旧库缺少关联继续 PARTIAL，不迁移或补写。

输出的 `scope=commit_audit_association` 和 `association_complete` 仅说明入库关联完整。回执 `receipt_present`/`posted`、job 状态分别记录；工具不验 A2 签名、不核实事实内容/FULL writer，也不证明分析完成。因此它补齐 C03 的逐条审计证据，不能替代原 C03–C05 的其他检查。A1/A2/worker 的正常证据与真实 XCTest 退出码仍须保存。测试机原生 Keychain 不可用时如实停止，不换文件 key。

本地入口检查见[自动验证记录](../evidence/rm5_queued_audit_local.md)，当前原生正常闭环及独立审计 CLI 结果见[登录后续报](../evidence/rm5_queued_audit_native.md)。本轮不创建远端资源；旧窗口已结束，取得新的窗口确认后才按上述顺序补真机 HTTPS 证据。

## 当前停点

合成数据、一次性测试密钥、零模型调用持续有效。异常与恢复 D01–D10、Mac 睡眠及首次解锁前继续后置；完整安全专项和长期运行证据不扩展为核心功能前置条件。必要 HMAC、防重放、密钥隔离、公私网、SQLCipher 和有效 A2 才释放数据的门禁保持。
