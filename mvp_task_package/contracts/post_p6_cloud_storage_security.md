# RW4 云仓库存储安全合同

> 本合同继续约束原 RW4 云仓库 profile；后续 relay 采用[新中转合同](post_p6_ciphertext_relay.md)。[0005](/docs/decisions/0005-railway-ciphertext-relay-mac.md)把健康仓库和密钥移回 Mac，暂停下文四服务两卷部署。新合同只对合成密文队列允许普通 SQLite，不扩大原健康仓库的明文许可。

2026-11-07 用户确认 sealed variable、健康正文仅在加密仓库持久化、首版无在线换钥/备份恢复三个取舍，并授权本地合成实现。本文在 Railway 范围内补充 [RW2](post_p6_railway_synthetic.md)和 [RW3](post_p6_private_integration.md)，原本地 WP1 的 Keychain 合同保持独立。参考[技术方案](/docs/railway_storage_security_proposal.md)。本轮不部署 Railway、不调用模型、不读取真实 HealthKit。

## 配置与存储

独立 `railway-secure-synthetic` profile，运行环境必须为 test，SQLCipher 必须启用、明文许可必须关闭。唯一仓库为挂载根目录下 `db/health.db`，仓库 ID 是 UUID；一次性显式 provision 建立空库及身份标记。常规启动不建库，空卷、缺少/错误身份、已开始删除、错误/缺失密钥、driver 缺失、卷不可用都拒绝启动。生产明文在任何 allow flag 下拒绝；本 profile 不授权生产数据。

SQLCipher 使用 `sqlcipher3==0.6.5` 固定 Linux wheel 和 SHA-256；内含 cipher/SQLite/crypto provider 以实际运行证据为准。key 是 32 字节安全随机数的 64 位小写 hex，经 `HEALTH_SERVER_DB_KEY` 注入，配置对象不显示 key。`HEALTH_SERVER_WAREHOUSE_ID` 为预期仓库 ID。所有业务、只读诊断和 readiness 使用同一受控连接入口，先设置 key，再读取并验证仓库身份；不得回退 SQLite。临时存储使用内存，主库/WAL 数据页由 SQLCipher 保护，SHM 与元数据不宣称加密。

批准的云端目标为 health-server 服务级 sealed variable＋预先构建的 digest 固定镜像。平台、部署管理员与运行进程在可信边界内；这是原本地禁止 env key 规则的云端差异。key 不进入镜像、仓库、日志、命令行和 worker/接收器；本地验收只以进程内随机 key 模拟运行时注入。平台配置与 sealed 行为须在后续远端验收另证。

### 仅限本轮合成验收的源码构建例外

用户在 [0004](/docs/decisions/0004-rw4-trial-source-build-exception.md) 明确允许 Trial 从私有 GitHub 仓库的固定审核 commit 构建，关闭自动跟随分支部署；源码和镜像保持非公开。本例外不满足、也不替代上述私有固定 digest 镜像与无密钥构建的正式目标，不适用于真实数据。

sealed variable 同时提供给 builds 和 deployments，不能宣称仅运行时可见。仅使用一次性合成 key；Dockerfile 不声明或使用密钥 ARG/ENV、不复制凭据文件。使用合成哨兵检查可见构建日志、镜像配置/历史与所有可取得文件层，包括已被后层删除的文件。未发现哨兵只能说明这些可观察产物中未检出，不证明 Railway 构建系统从未取得 key；不可取得的远端层、平台缓存/内部日志须列为证据缺口，不以本地同源码重建替代。

默认 Docker 构建的最终阶段必须为 runtime，validation 只供显式本地专项测试。一次性卷初始化绑定预期项目、环境、服务、卷和挂载，server 另绑仓库 UUID；只接管 root 所有的全新空卷或受控空子目录，未知文件、旧库、symlink、嵌套挂载、错误身份、重复初始化均拒绝。校验完成后只调整 allowlist 内权限，清空附属组、降至 UID/GID 10001，再执行既有 provision 或创建 receiver 元数据表；不监听网络、不自动进入业务。初始化中断的半成品不得自动重建或覆盖，核实后走独立资源回收。正常运行继续为非 root。

独立项目含 server、worker、sender、receiver 四个单实例服务及两个新卷。DB key 仅配置给 server 服务（含其平台构建），worker/receiver 不持有；reader、dispatch、Webhook 和设备凭据独立生成。首轮不启用 Edge Rules，8080 的同环境直连仍必须 HMAC。当前只准备本地实现与计划，未授权远端配置或部署。

### 持续生效的数据保护

Inbox JSON/Markdown 和报告文件在本 profile 下禁写。规范健康内容只在 SQLCipher 中持久化，通过获准接口在内存生成表达。普通接收器的安全测试模式保留事件标识/散列/完成状态，不保存 Markdown；启用此模式时拒绝含旧健康正文的收件库。receiver 的独立元数据卷仍列入删除清单。

不实现在线 rekey 或备份恢复。丢失 key 无法解密历史数据；疑似泄露时停止访问，按受控流程删除，再用全新卷/身份/key 建空仓库。改 key 变量不是换钥操作。

## 鉴权与撤销

公共/私网路由与 HMAC canonical request 沿用既有合同。健康库持久保存设备状态、已使用签名的 SHA-256 与到期时间、被撤销服务凭据的 SHA-256。验签通过后，在同一事务检查设备状态并登记签名，窗口内重复请求跨线程/重启仍拒绝；可淘汰窗口外记录。批次幂等与防重放分开。

实际 ingest 在写事务开始后再次检查设备状态及当前配置凭据是否已撤销，撤销和写入按事务顺序生效。撤销完成后新请求拒绝；已提交的数据保留。旧配置不得在重启时将撤销设备恢复为 active。显式 enroll 必须使用未撤销的新凭据；首轮 provision 可以登记合成设备。

worker、reader、dispatch 分别检查持久撤销摘要；Webhook 密钥由接收器配置轮换并重启使旧值失效。受控命令从环境读取凭据，不新增 HTTP 管理入口。删除前停止全部服务并排空在途工作；端口分离不构成进程或 DB key 隔离。

## 删除语义

- 断开同步：保持暂停，移除本机配对与 Keychain 凭据，保留本地队列和云数据；不声称远端凭据已撤销。
- 重新配对：仍须先验证候选 Server 与凭据；以 Outbox 中未完成批次的 device ID 核对队列归属，断开或重启后允许原设备恢复配对。待上传和失败批次均参与检查，存在其他设备的未完成批次时拒绝配对；已发送批次不阻止更换设备。
- 删除 iOS bridge 数据：暂停同步后删除应用自己的队列、anchor、缓存、配对和 Keychain；有未上传数据须明确确认丢失，失败保持暂停并可重试；不删除 HealthKit 数据。
- 撤销服务端凭据：受控命令禁用指定凭据并记录审计，健康数据保留。
- 删除仓库：要求服务停止并获得独占运行锁，核对预期 UUID 和固定目录结构，先写入持久删除状态，再删除 DB/WAL/SHM/journal、Inbox，完成后保留无健康内容的删除回执。错误身份、符号链接、未知文件或正在运行均拒绝；中断可按同一 ID 重试。audit_log 随仓库删除，不能继续提供历史审计。

本地受控删除仅删除明确指定的测试仓库文件，不配置 Railway 或声称平台 key 已删除。完整云删除还须停 worker/投递器、清理 receiver 卷、撤销各凭据、删除平台 key、卷及备份，区分卷删除的 48 小时保留窗口与最终完成。历史部署变量及底层副本保留在真实数据前另行核实。

## 本轮验收边界

本地：实际 Linux amd64 SQLCipher、正确/错误 key、重启及 WAL 恢复、空卷/错误身份/明文/只读/driver 缺失拒绝、正文不落盘、持久防重放/撤销、删除锁/中断/越界、双入口/worker/私网接收与 T25 回归。iOS 删除流程使用合成存储和模拟器验证。

本地通过记为 RW4 本地验收；RW4 整包保持 PARTIAL，远端重部署、sealed 配置、平台删除保留、当前签名 iPhone 和真实数据进入均不由本次测试替代。执行结果见 [STATUS](/docs/STATUS.md)。

本轮新增三组证据，分别判定：功能链路（上传、报告、ack、私网投递）、数据保护（SQLCipher、重放/撤销、正文禁落盘、权限、删除）、构建隔离（哨兵检查及不可观察部分）。前两组通过不得使第三组或 RW4 整包提前通过。
