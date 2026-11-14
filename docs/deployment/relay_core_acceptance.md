# 正常业务闭环优先验收计划

2026-11-11 用户调整执行优先级。本计划决定当前测试顺序和结论范围，原 [R01–R22 工作包条件](../../mvp_task_package/post_p6/relay_mac/README.md#验收矩阵)与[中转合同](../../contracts/post_p6_ciphertext_relay.md)保留；不改写历史验收记录，不新增产品功能。当前进度只维护在 [STATUS](../STATUS.md)。

本轮先回答“核心业务能不能用”。所有业务异常与恢复测试统一为**用户要求后置**；已通过的历史结果保留引用，不为此次重排重跑。未执行项目仍为 NOT_RUN，不补写 PASS。仅用合成数据、一次性测试密钥、确定性 worker，零模型调用。**暂不重新创建资源或部署 Railway**；本地可执行项连续推进，远端准备好后报告最小剩余条件，等待用户恢复部署。

## 1. 核心业务功能

| ID | 正常步骤与观察点 | 通过标准与证据 |
| --- | --- | --- |
| C01 配对与采集 | 独立合成 App 核对 Mac 配对指纹；手机创建身份、输出公开登记，激活一次性 upload HMAC；生成合成批次 | 不请求/读取真实 HealthKit；原始批次、完整信封与 checkpoint 写入手机受保护 Outbox；记录 batch/envelope 的脱敏关联，不记录密钥 |
| C02 HTTPS 与 A1 | **实体 iPhone** 使用固定 Railway HTTPS origin，发送合法签名请求 | TLS 正常且不跟随重定向；relay 在队列持久事务提交后返回 A1；记录服务端队列状态及手机“云端已收件，等待 Mac”。Mac 此时尚未开始拉取，手机批次仍保留；A1 后保留是必测正常流程 |
| C03 Mac 入库 | 正常启动 Mac owner，经 HTTPS 拉取、设备验签、解密和 SQLCipher 提交 | 核对事实、batch、commit、待处理 job、回执材料及审计的关联和计数，FULL 同步；记录在线入库耗时（小规模目标 5 分钟）；不以 healthz 代替入库结果 |
| C04 A2 与手机释放 | Mac 发布有效签名 A2，保持 worker 尚未启动，手机正常轮询 | 手机核对签名、公钥、归属、批次和信封绑定后清理对应 Outbox；界面显示“Mac 已入库”；此时 job 仍 queued、分析尚未完成，A2 不依赖 worker |
| C05 独立 worker | 启动独立签名 worker，正常 claim → 聚合 context → 确定性结果 → complete | job=done、结果协议/context hash/processed_days 与预期一致、完成审计存在；记录独立进程证据，不用 owner 内联函数代替 worker |
| C06 界面与事实一致 | 分别保存实际 App 的待上传、A1 等待、A2 入库界面及同一批次对应后台状态 | UI 计数与 Outbox/回执一致，不把“入库”或队列归零写成“分析完成”；模拟器 fixture 只能验证显示映射，不能代替真机实时一致性 |
| C07 处理结果 | 核对手机读取同一已确认批次的确定性处理结果 | 既有 RM5 真机窗口未覆盖 C07。新合成配对下的结果回程依[手机结果工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)独立验收 |

核心结论按范围报告：本地协议客户端、原生 Mac、模拟器 UI、实体 iPhone＋Railway HTTPS 分开。**完整核心闭环 PASS 必须包括实体 iPhone C01–C06**；独立 Swift 客户端通过不能替代。C07 的本地实现、模拟器显示、真机离线准备和真实 HTTPS 取件分别报告，不从后台任务完成推断手机已看到结果。设备或远端未运行则完整核心结论为 PARTIAL/NOT_RUN，原因明确，不归因于后置恢复测试。

## 2. 必要安全门禁

| ID | 执行时点 | 最小检查 |
| --- | --- | --- |
| G01 身份与密钥 | 本地运行前；配置/签名变化后复核 | 原生 Keychain 无文件/env 回退；签名/profile/访问组有效；SQLCipher 不明文回退；手机签名、Mac 解密/DB/A2 key 不上传；upload/consumer/worker 凭据隔离；可引用同源码、同签名和同布局的既有隔离证据 |
| G02 运行产物与空卷 | 远端监听业务前 | 固定审核私有 SHA、runtime 而非 validation；受控一次性空卷初始化、卷身份、非 root；Dockerfile 不声明秘密 ARG/ENV、不复制凭据；无模型 key；sealed 仍可能给 builds/deployments，构建隔离限制如实披露 |
| G03 入口与请求 | 先在独立服务私网直连，再在 HTTPS 业务上传前 | 匿名 healthz、合法 HMAC、缺失/错误签名、错角色/归属、同 nonce 重放、时间窗口及路由白名单。按[三组归属取证](relay_remote_synthetic_plan.md#g03-三组归属取证)核对同一已存在信封的原归属 `200`、不同设备及同设备异代 `404`。Mac API 仍仅 loopback |
| G04 验签才释放 | 正常 A2 前的受控协议检查 | 坏设备签名不入库；伪造或错绑定 A2 不释放手机副本；A1 永不释放。已有同源码负向结果可作为本地门禁，不重复执行已通过历史异常；若安全代码改变则聚焦复验 |
| G05 最小数据外发检查 | 配置前/正常链路后 | 仅合成 scope、一次性密钥、预期 HTTPS/loopback；正文和密钥不进日志；本地加密文件哨兵检查；确定性 worker，模型调用 0 |

G01/G02 本地适用项在公开监听前完成；G03 私网通过后才启用正常 HTTPS runtime，公网门禁通过后才上传合成批次。必要安全门禁失败不得放行。完整安全专项、压力/慢请求、长时间运行、全部平台文件层或底层物理擦除证据，不扩成核心功能前置。可观察的构建/平台证据限制仍单列；正式私有 digest 和构建环境不持有 DB key 的目标未满足时继续待验收。

即时 nonce 防重放属于安全门禁；跨重启持久 nonce 的恢复验证后置，产品机制保持开启。正常领取租约属于 C03/C05；租约竞争、到期恢复后置。正常 A1 持久提交属于 C02；崩溃/重部署持久性后置。

## 3. 后置的异常与恢复

下列每项统一标记 **用户要求后置**。历史结果见 [RM2](../evidence/rm2_queue.md)、[RM3](../evidence/rm3_delivery.md)、[RM4](../evidence/rm4_phone.md)、[iPhone 生命周期](../evidence/rm4_iphone_lifecycle_review_fix.md)、[iPhone 重启](../evidence/rm4_iphone_reboot.md)、[本地多批次](../evidence/rm5_native_multibatch.md)。引用只覆盖各报告原有平台、提交和范围；不据此补填远端通过。

| ID | 用户要求后置的测试 | 原编号 |
| --- | --- | --- |
| D01 | 断网、失败退避与重试；回前台、重开 App 恢复 | R11/R18，M06/M10 恢复部分 |
| D02 | 进程崩溃/退出/重启恢复；事务中断；A2 清理中断；worker 失败恢复 | R07/R10/R13/R14 |
| D03 | 重部署卷持久性、跨重启 nonce/撤销持久性 | R06/R07/R22，M03/M04 恢复部分 |
| D04 | 重复投递、重复 A2、同 batch 新 envelope 去重及幂等冲突 | R07/R11/R12 |
| D05 | A1/A2 回包丢失、回执保存后断连、回执丢失补发 | R07/R11，M06 |
| D06 | lease 竞争、到期、旧 lease、分析超时与任务回收 | R08/R13，M06 |
| D07 | 密文 TTL、回执保留期、到期竞争与过期重投；真实 72 小时/30 天证据 | R09/R19，M09 |
| D08 | 手机/云端容量不足、磁盘不足、写入失败与超大批次恢复 | R16/R17，M08 容量部分 |
| D09 | Mac 整机睡眠/唤醒恢复、长期离线与积压恢复 | R18 |
| D10 | 断开后重连、换凭据恢复、显式清理失败恢复、仓库重建 | R15/R20 |

慢请求、并发/压力与长期稳定性专项另行后置，不混成正常功能前置。iPhone **首次解锁前**验收继续暂缓；已有实际锁定/解锁保护证据保留，不要求用户再次锁屏、睡眠或重启来运行核心测试。后置项未执行不得记 PASS，也不改变 RM3/RM4/RM5 的完整包条件。

## 4. 运维、清理与最小剩余条件

仍执行资源 allowlist、6 小时/$1 既定上限提案、真实套餐/余额/配额回读、固定 SHA 与私有源码临时权限、用量记录，以及仅本轮资源/密钥清理。预算是操作上限，非已配置平台 hard limit；日期/余额不可沿用历史快照。旧 RW2 不动。项目软删除、卷最终回收及账单分别记录，清理不等于恢复测试。

后续任务按顺序组织，当前授权、状态及证据见 [STATUS](../STATUS.md)：

2026-11-13 [RM5 实体 iPhone HTTPS 正常闭环](../evidence/rm5_final_remote_window.md) C01–C06 已通过，包含真机待上传、逐条入库审计和完整 XCTest 退出 0。本地 `--core-only` 历史范围见[原生验收与真机预检](../evidence/rm_core_native_pass.md)，取证操作见[真机入口](relay_iphone_native.md)。若后续需要新窗口，开窗前刷新设备连接、profile 和 Mac 会话，并用既有实体离线入口实际启动 XCTest。

| 部署前最小剩余条件 | 核对方式 |
| --- | --- |
| iPhone 与 Mac 就绪 | 目标 iPhone 解锁并连通开发连接，按审核 SHA 构建独立合成 App，核对 profile。创建 Railway 资源前使用[实体离线 `prepare` 入口](relay_iphone_native.md)运行 XCTest，读回 build ID、配对准备、公开登记和本轮 scope 清理。使用 `.invalid` origin 并保持未激活。在 Mac 的 Aqua 登录会话复核原生 Keychain 可用 |
| 部署输入与平台余量 | PR #33 初始化修复已合并；本轮原生入口变更审查后冻结新的私有源码 SHA 与 runtime 构建目标，核实临时单仓库源码授权，回读旧 RM5 的卷回收和实际套餐、余额、配额。具体参数以[远端执行计划](relay_remote_synthetic_plan.md)为准 |
| 卷布局与部署通道 | 本地初始化须覆盖远端出现的 `lost+found` 布局和 `/data/queue`，通过后冻结新审核 SHA；只读确认卡成功不代表写操作可用，配置 SHA 不代表实际部署 SHA。按[初始化说明](relay_remote_synthetic_plan.md#一次性初始化与平台差异)核对 |
| 新窗口与写操作确认 | 用户确认独立合成窗口、6 小时/$1 上限及本轮清理范围。核对部署和删除的确认入口，或由用户完成最终页面提交 |

本轮受限窗口已结束。后续若获新窗口授权，先完成审核 SHA、平台、实体离线 XCTest 和 Mac 预检，再创建资源。通过门禁后，先确定该轮固定 HTTPS origin，再在真机生成公开 enrollment，核对 Mac 和 relay 的绑定后配置一次性 upload HMAC。签名私钥、Mac 仓库和解密密钥均留在端侧。按受控初始化 → G01–G03 → C01–C06 → 证据与清理执行，G04/G05 随正常链路核对。D01–D10 继续后置。

远端先完成实际 SHA、卷初始化、非 root 启动和私网 G03。私网通过后再开启 HTTPS，并使用同一运行实例、配置和三组控制信封完成公网 G03。两侧通过后，撤销并回读三个探针凭据和配对，停止 probe 并移除其输入。relay 保留已撤销的预检绑定及有效的 consumer 配置，等手机公开 enrollment 就绪后，再按[三组归属取证](relay_remote_synthetic_plan.md#g03-三组归属取证)替换配置并回读。同一仓库和卷身份继续用于手机，预检信封由领取查询排除并单独计数。手机激活以替换和隔离确认通过为前置；Mac owner 仍在手机 A1 后启动。准备失败时先完成平台排障。

### 实体 iPhone 正常链路执行清单（恢复部署后）

1. 使用独立 `local.openhealthagent.rm4synthetic.HealthBridge` App，核对当前源码/签名/profile。启动真实 App，不带 `relay-queued` 等 fixture 参数；选择“配置密文中转（仅合成数据）”，不进入真实健康授权流程。
2. 为新 scope 生成 Mac 原生 Keychain 身份与公开 `oha-relay-pairing-v1` offer。固定 origin、仓库/代次和 Mac 公钥；通过可信本机通道传给手机，人工核对指纹。手机生成自己的签名身份并输出 `oha-relay-device-enrollment-v1`；不得把 CLI 的 PhoneSyntheticProbe 公钥登记给手机，或复制其私钥到手机。
3. 受控本机配置步骤使用该 enrollment 的 device/signing/upload ID 和公钥，分别生成 Mac `owner.json` 与 relay sealed 配置，另生成一次性 upload HMAC。调用现有 `MacConfig`/`RelayConfig` 验证配置；通过现有 `mac_admin init` 初始化新 SQLCipher，准备 `mac_runtime --config <owner.json>` 启动命令，留到第 5 步才执行。以手机配对、upload 凭据和 consumer 配置替换 relay 预检配置，回读同一仓库、卷身份和两端手机绑定；确认已撤销的探针归属仍被隔离后，手机输入 upload key，并通过合法未知信封查询完成激活。Mac private key 留在本机 Keychain。配对格式与现有入口见[手机 runbook](relay_phone.md#配对与恢复)。
4. 暂不启动 owner/worker。在手机点正常同步生成合成批次，使用[原生入口](relay_iphone_native.md#待上传与逐条审计取证)暂停首次上传、截图非零待上传并只读核对真实 Outbox；放行后观察 A1。用只读、脱敏的队列元数据检查持久记录已为 queued，Mac 事实仍为 0；截图和计数关联同一个批次。不能用手工构造 A1 或内存协议 peer 替代。
5. 启动 owner，观察 SQLCipher 的事实、任务及回执材料；用只读审计快照逐条关联 commit/job/ingest/receipt 与上传前散列，再由手机正常轮询验证 A2。快照只证明关联，不代替事实、FULL 同步或 A2 验签。手机 Outbox 对应批次清空，UI 为“Mac 已入库”；此时独立 worker 尚未启动，job 为 queued。设备容器检查只读本轮独立 App 的合成目录，结果仅保存计数/散列，不导出密钥。
6. 按 [Mac worker 运行说明](relay_mac_processor.md)启动独立签名 worker。核对 job=done、持久确定性结果、context hash 与完成审计；不把手机上“分析更新时间：暂不可用”改成未经实现的状态。此处只核对 C01–C06，手机结果回程依 C07 工作包执行。
7. 记录 C01–C06、G01–G05 的实际证据，结束时清理本轮手机/本机/云端合成归属；不运行断网、重开、重启、重部署、过期、竞争或睡眠注入。

当前 `rm5_remote_session.py` 自动创建的是 **CLI 身份**，不能直接当作上述真机会话编排器。真机配置必须按第 2–3 步以手机公开 enrollment 组装并校验，继续复用现有 Keychain/config/admin/runtime 接口；实际 ID/origin 在获准新窗口后产生，不预先伪造。不把这份执行清单记为已经完成的真机验收。

真机操作优先复用现有 Apple 原生 XCTest 和仓库已有的滚动/控件定位辅助方法。报告分别列出准备、C01–C06 和清理结果；中止后即使清理成功、XCTest 退出 0，未执行的业务步骤仍为 NOT_RUN，不能输出核心 PASS。已固化的 [rm5_iphone_core.py 入口](relay_iphone_native.md)将 `prepare` 与 `physical` 分开，并使用当前 session 的阶段记录判定；本地预演不能替代远端真机业务。Mac/worker 证据仍按同批次单独核对。

## 5. 可执行的本地入口与报告口径

```bash
python3 -m pytest -q scripts/test_rm_core_session.py
swift build --package-path packages/relay-security --scratch-path /tmp/oha-rm5-phone-build --product PhoneSyntheticProbe
python3 scripts/rm5_remote_session.py --self-test --core-only \
  --origin http://127.0.0.1:18386 --output /tmp/rm-core-new-session \
  --native-build /path/to/current-signed-build \
  --phone-binary /tmp/oha-rm5-phone-build/out/Products/Debug/PhoneSyntheticProbe
```

当前签名产物先核对源码/hash/entitlement。使用真实 Keychain/SQLCipher；-25308 等访问失败如实记为本轮环境未就绪，不改成文件 key，不覆盖过去通过记录。模拟器只选择 `HealthBridgeTests/RelayAppTests/testSyntheticSourceHasFixedDataAndNeverRequestsHealthKitAuthorization` 与 `HealthBridgeUITests/HealthBridgeUITests/testRelayCoreStatesAndSyntheticOnboarding`。它们不证明实际 HTTPS 或真机运行。

四类报告必须同时写明范围：

| 类别 | 独立结论要求 |
| --- | --- |
| 核心业务功能 | 分列本地/真机远端；逐项 C01–C06，C07 以自身验收记录单列；通过部分直接写 PASS，不被未跑恢复项模糊 |
| 安全门禁 | G01–G05 的执行/引用证据与平台限制；未满足的必需门禁禁止公开业务运行 |
| 后置的异常与恢复 | 用户要求后置；保留历史 PASS，新增环境未跑仍 NOT_RUN；不作为核心结论阻断 |
| 运维与清理 | 本轮资源、费用和密钥/目录清理；pending 单列，不覆盖核心结果 |

整包 RM3/RM4/RM5 仍按原完整条件判定；未全部满足继续 PARTIAL。测试脚本的局部 PASS、UI fixture PASS、历史协议 PASS 都不等于实体 iPhone＋Railway 全链路 PASS。
