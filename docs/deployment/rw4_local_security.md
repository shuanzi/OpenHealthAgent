# RW4 本地安全运行与验收

本轮只允许合成数据、确定性 worker 和本地隔离容器，模型调用为 0。批准的存储、撤销和删除语义见[云仓库合同](../../contracts/post_p6_cloud_storage_security.md)。不得把下列命令指向现有个人数据或 Railway 资源。

## 可重复验收

在 RW4 工作树根目录，使用 Docker Compose 和支持本项目语法的 Python：

```bash
make rw4-storage-tests
make rw4-local-check
make rw4-remote-images
make rw4-init-check
make rw4-build-isolation-check
npm --prefix packages/openclaw-health test
```

`rw4-storage-tests` 构建独立 Linux amd64 验证镜像，在无网络、只读容器和临时目录运行实际 SQLCipher 测试与既有 server/RW3 回归。runtime 阶段按 SHA-256 安装 wheel；validation 阶段另装测试依赖，部署目标只使用 runtime。

只安装 `requirements-dev.txt` 的普通开发环境使用 `make health-server-check`，`make test` 也调用该入口。普通入口明确排除 `test_rw4_storage.py`；无需 SQLCipher 的配置拒绝测试位于 `test_config.py`，仍然执行。RW4 验收必须另外运行 `make rw4-storage-tests`：加密专项没有缺驱动自动 skip 或明文替代路径。

`rw4-local-check` 每次创建随机项目名、独立仓库/收件卷、随机测试 key 和服务凭据，先执行显式 provision，再启动 server、worker、发送器与接收器。合成 fixture 经签名进入 8080，随后核对加密 DB 中报告/ack、私网投递、无 Markdown 留存、重启与撤销。结束时停止全部服务，验证仓库删除可重试，清除该次专属容器、网络与卷。

`rw4-remote-images` 只构建并校验本地 server、worker、integration 三个镜像，默认构建最终阶段为 runtime；integration 同时供发送器与接收器使用，不依赖本机代码挂载。需保存本地 image ID 与源文件摘要时运行 `python3 scripts/rw4_image_check.py --report <新输出路径>`，不覆写历史证据。Trial 私有源码构建、一次性初始化与后续验收步骤见[远端准备](rw4_remote_readiness.md)。

`rw4-init-check` 使用独立 root 所有、volume-nocopy 的新卷，在无网络容器内验证身份绑定、空卷降权初始化及拒绝路径；临时 root 只用于该测试，产物为 UID/GID 10001。`rw4-build-isolation-check` 使用临时上下文与合成哨兵检查日志、镜像配置/历史和全部导出层；需要回执时运行 `python3 scripts/rw4_build_isolation_check.py --report <新输出路径>`。检查不调用 Railway，不证明平台构建系统从未取得 key，不把本地 image ID 当远端 digest。

只有 server 的 8080 绑定宿主回环；8787 绑定 Compose 内部网络接口。内部探测使用 `health-server.railway.internal:8787`，不使用 localhost。worker、发送器和接收器只有内部网络，未知出站访问不可用；server 还使用原 RW1 socket tripwire。不要用 `docker compose config`、环境变量 dump 或完整 `docker inspect` 输出作为验收附件。

本地 key 由驱动在内存中生成，通过子进程环境传入容器。受信任 Docker 管理员仍能查看容器环境，与已接受的管理者信任边界一致。测试只输出状态、计数和版本，不输出 key 或健康正文。

## 受控运维入口

`python -m health_server.storage_admin` 支持 `provision`、`revoke-device`、`enroll-device`、`revoke-token`、`delete`，仅本地/容器操作，无平台 API，也没有公开管理路由。运行前配置独立的合成 profile、固定 DB/Inbox 路径和预期仓库 UUID；key/设备/服务凭据只从环境注入，禁止放进命令行或仓库文件。

| 操作 | 约束与结果 |
| --- | --- |
| provision | 只接受全新空仓库或空的 db/inbox 目录，生成身份标记并建加密 schema；不会迁移明文库或覆盖已有数据 |
| revoke-device `--device <合成设备标识>` | 在事务中禁用设备和当前 secret 的摘要；实际 ingest 会再次检查，重启不会重新激活 |
| enroll-device `--device <合成设备标识>` | 由运维先更新配置中的凭据；拒绝已经撤销的 secret，再显式启用该设备 |
| revoke-token | 从 `RW4_REVOKE_TOKEN` 读取 worker/reader/dispatch token，在同一事务写入撤销摘要和 operator 审计；审计不含 token 或摘要，写入失败则撤销也回滚。成功后旧值不能通过新的鉴权；不要把 token 值作为参数 |
| delete `--confirm-id <仓库 UUID>` | 停止 server 并获得独占运行锁；核对资源 allowlist，删除 DB/sidecar/Inbox，保留无健康内容的状态回执。key 丢失也可执行；不宣称平台 key 或其他卷已删除 |

删除须先停止上传、worker、投递器与 receiver，并等在途请求结束。遇到运行锁、错误 UUID、符号链接或未知文件时保持关闭并核实，不能用删除锁文件绕过检查。部分删除后，标记为 `deleting` 的仓库拒绝启动；修复失败原因后使用同一确认 ID 重试。`deleted` 状态不可再次 provision；新仓库需要新卷、UUID 和 key。

receiver 的独立卷保存通知去重元数据，也必须按已核对的资源清单删除。测试驱动只清理自身创建的随机项目资源。对真实云资源执行删除、key 移除或平台备份操作均不在本轮授权内。

## iOS 与后续门槛

App 分别提供“断开同步”和“删除本机 bridge 数据”，确认框说明 pending/failed 队列的不同结果及云数据保留。清理先暂停，同步/配对/权限请求进行中时提示稍后重试；清理失败会持久记录待完成动作，App 重启后保持暂停。Keychain 删除、应用 Outbox/anchor 清理均可重试，不写入或删除 HealthKit。

模拟器使用本地 ad-hoc 签名执行 Keychain 测试；禁用代码签名可能得到缺少 entitlement 的 `-34018`，不能当成删除成功。当前签名 iPhone、Data Protection、云托管同意和真实数据上传仍须后续验证。

本轮不安装 KMS、不配置 sealed variable、不部署新环境。远端需另外验证本轮例外下固定审核 SHA、关闭自动部署、变量注入、实际挂载权限与重部署、平台 key/日志/卷/备份保留，以及套餐与费用。正式私有固定 digest 镜像及无密钥构建目标继续待验收；RW4 整包与真实数据门槛见 [STATUS](../STATUS.md)。
