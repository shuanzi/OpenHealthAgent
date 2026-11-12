---
evidence_id: rm5-iphone-https-normal-2026-11-12
work_packages: [RM5]
checked_at: 2026-11-12
code_baseline: 7ef7c601b6c0886a1dbb75590d7245936b37ee0f
worktree_state: dirty
change_manifest: rm5_iphone_https_normal_manifest.json
environment: macOS, native Keychain and SQLCipher 4.20.0, Xcode 27.2, physical iPhone XS Max iOS 18.7.7, Railway Trial
data_class: synthetic
commands:
  - command: xcodebuild test-without-building, testRM5PhysicalHTTPSCore, isolated signed physical runner
    result: FAIL in cleanup UI assertion; prepared, HTTPS, A1 retained, A2 released and phone_complete observed
    exit_code: 65
  - command: two separate MacSyntheticWorker --once processes; scoped SQLCipher and relay readback
    result: PASS, 2 batches, 1 fact, 2 signed receipts, 2 deterministic completed jobs
    exit_code: 0
  - command: stop the window's mac_runtime owner with SIGTERM after collecting business evidence
    result: STOPPED, expected operational cleanup; not a recovery test
    exit_code: 143
  - command: python -m pytest -q scripts/test_rm5_iphone_core.py scripts/test_rm4_iphone_lifecycle.py scripts/test_rm_core_session.py
    result: PASS, 40 tests and 20 subtests
    exit_code: 0
  - command: XcodeBuildMCP test_sim, only testRM5PairedCleanupReturnsToWelcome
    result: PASS, 1 test; simulator fixture only
    exit_code: 0
  - command: phone_scope.py cleanup; delete five native Mac keys and read each back
    result: PASS, all five returned errSecItemNotFound -25300; local warehouse removed
    exit_code: 0
result: PARTIAL
limitations:
  - C06 lacks a physical nonzero queued-state capture; A1 and A2 UI states were captured
  - Original physical XCTest exit 65 remains; the cleanup assertion fix was verified locally only
  - Private request checks preceded phone business but not initial public listener exposure
  - Service commit audit rows were not individually exported; transaction code and existing tests are supporting evidence only
  - Source-build secret isolation, image layers, physical volume purge and final bill remain unproven or pending
  - Business exceptions, recovery, sleep and before-first-unlock remain deferred by the user
---

# RM5 实体 iPhone HTTPS 正常链路

实体 iPhone 的正常采集、HTTPS 上传、Mac 入库、有效 A2 释放与独立确定性 worker 已实际跑通。**C01–C05 的功能行为通过**；本轮共 2 个批次，其中样本数分别为 1 和 0，最终只有 1 条合成事实，不将空批次计为第二条健康事实。全程零模型调用，没有进入真实 HealthKit 授权或采集。

完整核心结论仍为 **PARTIAL**：C06 已有 A1/A2 的真机界面和同批次后台记录，但没有捕获非零“待上传”的真实瞬态。清理断言导致原始 XCTest 退出 65，不能把整条自动化入口记为 PASS。RM3/RM4/RM5 整包继续 PARTIAL；这些明确限制与后置的异常测试分别报告。

## 核心业务功能

| 项目 | 本轮实际结果 |
| --- | --- |
| C01 配对与 Outbox | PASS。真实 App 核对公开指纹、生成自己的签名身份；上传密钥由用户直接输入 SecureField。两批原始数据与完整密文信封留在受保护 Outbox，信封按手机登记公钥核验 |
| C02 HTTPS 与 A1 | PASS。手机直接访问 Railway HTTPS；relay SQLite 只读回读为 2 条 queued，密文长度大于 0，信封散列与手机完全一致；此时 Mac 事实/批次数均为 0，手机仍保留 2 批 |
| C03 Mac 入库 | 功能 PASS。真实 Keychain/SQLCipher 4.20.0，FULL 同步；2 batch/commit、1 fact、2 queued jobs、2 已发布回执。owner 启动后约 12.45 秒的只读快照已观察到这些记录，属于观察上界，不是延迟分布。逐条 `relay.batch.commit` 审计行未单独导出，仅有同事务实现与既有测试支撑，不冒称本轮逐行审计核对 |
| C04 有效 A2 | PASS。逐项核对手机 batch/body hash、Mac commit 和 A2 签名/绑定；relay 两条记录为 committed、密文列已逻辑清除。手机正常轮询后 Outbox=0；此刻 worker 尚未启动，job 仍 queued、worker 完成审计为 0 |
| C05 独立 worker | PASS。两个独立签名 `MacSyntheticWorker --once` 进程经 loopback API 完成任务，均退出 0，无 stdout/stderr；随后 job=done 2、完成审计 2，持久结果与确定性计算逐项相等 |
| C06 UI 与事实 | A1/A2 部分 PASS：实际界面分别显示“云端已收件，等待 Mac：2”和“Mac 已入库”、三项队列均 0；与同批次文件、队列、回执一致。非零“待上传”瞬态未取证，C06 整项 PARTIAL |
| C07 结果入口 | 功能缺口确认。仍显示“分析更新时间：暂不可用”，没有“查看处理结果”。后台处理完成不能称为用户已能在手机查看结果；此次未增加产品功能 |

两张原生截图：[A1 保留批次](rm5_iphone_https_a1.png)、[A2 后释放](rm5_iphone_https_a2.png)。这是实际真机业务画面，未使用 fixture。脱敏计数、步骤、实际退出码和私有原始证据的散列见[结果摘要](rm5_iphone_https_normal_results.json)。证据中手机阶段与 Mac/worker 分开，手机入口 JSON 的 `mac_sqlcipher_and_worker: NOT_RUN` 表示该入口自身不判定后端，后端结论来自独立原生进程与持久记录。

## 安全门禁与构建证据范围

远端 runtime 始终固定审核提交 `3ddd6e7f90dc65066540cc62b3cbd7a298cda01c`。本地验收基线为 PR #35 合并后的 `7ef7c60` 加测试入口修改，实体运行时的准确文件散列另存于结果摘要的 `physical_build_manifest`；清理断言的后续修复不回填成真机已验证。产品 App 和 relay/Mac 业务代码本轮均未修改。

| 门禁 | 执行证据与限制 |
| --- | --- |
| G01 | 窗口前原生 Keychain 创建/读取/清理通过，iPhoneOS App/runner 的签名与 profile 检查通过。实际入库使用 SQLCipher，未采用文件密钥或明文回退；手机签名私钥及 Mac 仓库/解密/A2 私钥留在端侧 |
| G02 | 受控一次性初始化 `/data/queue` 通过；远端 UID/GID=10001，目录 0700、DB 0600，WAL，实际 SHA 匹配；运行文件检查没有 validation 测试阶段或 Mac 处理代码。默认 runtime 构建，源码仓库保持私有，关闭跟随分支部署 |
| G03 | 私网直连 8080 和公网 HTTPS 均通过 healthz、合法/缺失/错误 HMAC、即时 nonce 重放、过期时间戳、upload 不能 claim 以及路由白名单检查。**顺序有偏差**：预检 runtime 和公网域名先于私网探针存在；两侧检查均在真实手机业务上传前完成。不能声称完全满足原计划“私网检查后才公开监听”的时序。Mac API 仅 loopback，Edge Rules 暂缓 |
| G04 | 本轮实际 A1 留存与有效 A2 才释放通过；坏签名/错绑定的拒绝沿用同业务源码的[本地协议证据](rm4_phone.md)与[正常原生闭环](rm_core_native_pass.md)，未以重放历史业务异常扩大本轮范围 |
| G05 | 当前和前次一次性 upload/consumer 值扫描可见 build/runtime、owner 与 XCTest 日志未命中；owner 日志 0 字节。Mac 加密文件没有 SQLite 明文头及合成正文哨兵；确定性 worker、模型调用 0 |

sealed variables 仍可提供给 builds 和 deployments。Dockerfile 不声明或使用秘密 ARG/ENV、不复制凭据；可见日志及运行文件检查**不证明平台构建系统从未取得秘密**。本轮未检查远端完整镜像文件层，正式私有固定 digest 与无密钥构建的原条件继续待验收。数据保护行为与构建隔离的证据分开，不外推到真实数据。

## 验收入口修复与原始失败

早先手动输入阶段，公开 upload 身份发生变化、登记开关关闭，保存按钮不可用；该次未进入 HTTPS，旧一次性身份已撤销。入口现在在交接前确认开关，收到无密 `submit` 后以及有界等待保存按钮后，重新比较完整公开 enrollment；不匹配即记录布尔诊断并停止，不读取或打印 SecureField 内容。

生成的 `.xctestrun` 不保留系统自动截图/录像，仅保留主动采集的业务截图。公开哨兵检查以及实际结果包清单均未发现自动视频；实际结果包含两张 A1/A2 图片和无密的控件说明。该措施仅说明保留策略和可见附件，不能保证平台运行期间从未采集。旧失败结果包中的输入过程附件在凭据撤销后已从本轮临时目录清除。

成功业务后的 teardown 点击“删除本机数据”，App 清理成功并从已配对标签页返回欢迎页；旧断言只等原设置页的 `removal-message`，所以报 FAIL，XCTest 真实退出码为 **65**。后续独立递归容器回读确认 scope 为空，不能据此修改历史退出码。最初报告命令误传了 0，但仍因 cleanup FAIL 拒绝通过；本记录采用回读的 65，不采用误传参数。

本次修复仅调整测试：已配对场景可接受返回启用的合成欢迎入口、无清理错误且已退出标签页；原先未配对的草稿仍须看到明确完成消息。新增 simulator `relay-committed` fixture 检查该过渡，并确认一个原本未配对的欢迎页不能冒充清理成功。1 项 UI 回归、40 项 Python 测试和 20 个子用例通过；没有为了这处断言重跑真机或重新部署。

## 后置的异常与恢复

[D01–D10](../deployment/relay_core_acceptance.md#3-后置的异常与恢复)全部保持“用户要求后置”。断网重试、生命周期、崩溃/重启、重部署持久性、重复/冲突、回执丢失、租约竞争/到期、TTL/容量、Mac 睡眠等本轮均未执行，不新增 PASS。首次解锁前继续暂缓；历史通过结果不改写。为首次业务接入更新临时测试身份和运行配置，不作为重部署恢复验收。

## 运维、费用与清理

2026-11-12 21:47–22:57（Asia/Shanghai）运行本轮独立 Trial 项目，约 70 分钟，少于 6 小时。创建前回读余额约 $4.77、剩余 22 天；使用 relay、一次性私网 probe 和一个 500 MB 卷。结束前项目用量界面显示 Memory $0.0004、CPU $0.0001、其余四舍五入为 $0.0000，总计约 **$0.0005 已记录用量**。这不是最终账单，可能存在计量延迟与删除保留期费用；$1 是操作预算，未设置会影响原 RW2 的 workspace hard limit。

| 清理对象 | 回读结果 |
| --- | --- |
| 手机 | 原生删除操作后独立 App scope 递归回读为空；测试进程已结束。未删除 Apple 健康或其他 App 数据 |
| Mac | owner 收到结束信号并退出 143，两个 worker 先前已退出 0；仅删除本轮仓库及五项 Keychain，逐项读取均为 -25300；配置、一次性上传密钥文件和旧输入附件已删除 |
| Railway | 连接器删除再次被自动审批以“用户未批准”拒绝；用户在 Danger 页面完成本轮项目删除。回读部署 REMOVED、活动列表只剩原 RW2。项目 `deletedAt` 为两天后的保留期标记，服务/卷元数据仍存在：**物理回收待平台完成** |
| 临时访问 | workspace SSH 公钥已撤销并核实不存在，本机对应密钥文件已删除；本轮 GitHub App 已卸载，刷新安装列表无 Railway App。只撤销本轮新增授权 |
| 原 RW2 | 未修改；清理后仍 2/2 服务在线 |

本轮窗口已结束。下一步只保留 C06 真实待上传状态、逐条入库审计取证，以及平台最终回收/账单核对；再跑远端需新的受限窗口。完整包的后置项和构建隔离条件继续待验收，不因本次正常功能交付而宣布整包完成。
