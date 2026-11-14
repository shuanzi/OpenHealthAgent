# RM2 密文中转的本地运行与验证

本入口仅用于合成数据、一次性密钥和零模型调用。它不配置 Railway，不改动原 RW2 服务，也不启动 Mac 处理器。协议参数以[中转合同](../../contracts/post_p6_ciphertext_relay.md)为准，验收范围见 [RM2](../../mvp_task_package/post_p6/relay_mac/README.md#rm2-密文队列与接口边界)，当前结果见 [STATUS](../STATUS.md)。

`relay-synthetic` 使用独立 Python 启动入口，只挂载匿名 `/healthz` 和精确的 `/relay/v1` 路由。上传与消费分别验证 HMAC、作用域和持久 nonce；同网络直接访问 8080 也不绕过鉴权。旧健康 API、管理、文档及模型路由均未挂载。

## 复跑本地验收

需要 Docker 和已安装 RM1 固定依赖的 Python 3.12 虚拟环境。主机 Python 只生成内存合成密钥与测试消息；测试依赖在 validation 镜像内按 hash 安装，普通 `make test` 不隐式安装这些专项依赖。

```sh
python3 scripts/rm2_local_check.py --report /tmp/rm2-results.json
# 也可在相同虚拟环境执行 make rm2-local-check
```

脚本构建两个本地镜像，并创建随机命名的内部网络、一个新卷及一个 relay 容器。它运行真实 30 秒业务预算、进程退出、容量、TTL 竞争和角色边界测试，再从隔离的客户端容器访问实际 runtime，验证请求头/body 期限、重启、A1/A2 和直连。测试结束回收本轮容器、卷、网络及临时配置文件；保留本地镜像以供后续包复用。清理失败会返回非零，不把失败隐藏为通过。

完整入口拒绝 Python 优化模式，以 JUnit 报告核对必需测试模块均执行且无失败、错误或跳过。脚本门禁可单独使用 `python -m pytest -q scripts/test_rm2_tools.py` 验证，模拟 Docker 命令和报告即可。完整入口含已后置的恢复项，当前按[核心验收计划](relay_core_acceptance.md)的优先级安排复跑。

Mac 与手机的测试私钥只在主机验证进程内使用；发给 relay 的配置只含公钥、随机身份与一次性 upload/consumer HMAC。运行记录不输出这些配置。构建不接收秘密 ARG/ENV，不复制凭据文件，默认最终阶段为 runtime；validation 目录和 pytest 不在 runtime 中。

## 配置、初始化与运行

受控配置由 `OHA_RELAY_CONFIG` 提供，严格要求以下字段，未知字段拒绝：

| 字段 | 要求 |
| --- | --- |
| `profile`、`synthetic_only` | 固定为 `relay-synthetic`、`true` |
| `warehouse_id`、`volume_id` | 新建时生成的 UUID，启动须与卷中身份完全一致 |
| `pairings` | 可信本地登记的 device/epoch、三个用途的 key_id 及公钥；无私钥 |
| `credentials` | 独立 upload/consumer 凭据；包含 principal/key UUID、角色、仓库及 32 字节 base64url HMAC；upload 另绑 device/epoch |

字段结构由 [relay_config.py](../../services/health-server/health_server/relay_config.py)校验。relay HMAC 可由运行环境提供；这不能套用于 Mac 的 DB/解密/回执私钥。平台 sealed variable 的构建可见性与正式构建隔离目标仍按既有决定处理；本包没有平台隔离证明。

新卷必须先显式执行一次管理命令 `python -m health_server.relay_admin --synthetic init`，然后执行 runtime。初始化只接受空目录，写入版本与仓库/卷身份，使用 FULL/WAL，并在成功完成后移除初始化标记。重复、半初始化、错误身份、损坏、权限不符的卷均拒绝；runtime 绝不自动新建数据库。初始化失败保留标记供人工诊断，不能通过简单重启覆盖。

runtime 默认命令为 `python -m health_server.relay_runtime`，固定非 root UID 10001、挂载 `/data`、单进程锁、双栈 8080、只读根文件系统。仅队列目录可写；探针不占四个业务执行名额。30 秒响应超时不会取消仍在执行的任务或提前归还名额。过期扫描失败时停止服务，避免失去清理能力后继续运行。

管理动作只有本地 CLI：`revoke-credential <principal_id> <key_id>`、`revoke-device <device_id> <pairing_epoch>`、`retry-quarantined <envelope_id>`，均需 `--synthetic` 与当前受控配置。它们不提供公网路由；撤销和恢复在 SQLite 事务中记录脱敏审计。恢复不改变 TTL，也不生成手机确认。修改原有身份对应的秘密或公钥会拒绝启动；更换鉴权凭据须使用新的 key_id，并单独撤销旧凭据。

## 数据与证据边界

relay 普通 SQLite 只保存签名密文、最小元数据、公钥、凭据绑定摘要、nonce 与审计；不解码健康 schema。每次 A1 接收时预留该条的回执空间，满额拒收新件，保留旧件。A2 验签、租约检查、状态提交和逻辑删除密文在同一事务；进程退出验证证明事务恢复，不证明底层突然断电的全部耐久性。

本地网络为 internal；未知出站请求被拒绝。哨兵扫描覆盖可见日志、队列文件、镜像配置与解压后的层；未检出不等于平台构建系统从未获得密钥，也不等于卷物理擦除。真实 HTTPS、Railway 额度/卷行为与平台清理留到 RM5，Mac 原生入库留到 RM3，手机两级确认与真机保护另按 RM4 验收。

## 手机结果回程双入口门禁

```bash
PYTHONPATH=services/health-server python3 scripts/phone_results_local_gate.py
```

脚本只监听本机回环地址，先通过 8080 为三组独立合成归属实际写入上行、领取、签 A2 和持久结果。随后在同一个 RelayApp 和队列的本地 HTTPS 入口用 consumer 重送同三份已签密文，逐条收到不缓存的空 `200`。核对重送前后对象和截止时间一致，再确认同归属可读及验签解密、不同设备及同设备异代固定拒绝、错误角色、HMAC、即时 nonce 重放和匿名健康探针。结束后撤销三组测试凭据及配对，核对结果密文已移除、原 A2 保留在临时队列，随后清理临时队列和证书文件。

HTTPS 使用一次性本地 CA，只在脚本客户端配置该证书信任。若 8080 已被占用，入口会直接停止。该结果覆盖本机同应用双入口，Railway Edge／真实环境私网及实体 iPhone 的系统信任链另行取证。脚本不接收远端 origin 和用户数据，模型调用为零。
