---
evidence_id: rm2-local-queue-2026-11-08
work_packages: [RM2]
checked_at: '2026-11-08T22:31:48+08:00'
code_baseline: 702963fc57eff515f168315ba13cf0861ca4fbf4
worktree_state: dirty
change_manifest: docs/evidence/rm2_queue_manifest.json
environment: macOS 27.2 arm64；Docker 29.8.2 / Linux amd64；Python 3.12；SQLite FULL/WAL
data_class: 一次性合成密钥与密文；模型调用 0；Railway 操作 0
commands:
  - command: /tmp/oha-rm1-20261108/bin/python scripts/rm2_local_check.py --report docs/evidence/rm2_queue_results.json
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python -m pytest -q services/health-server/tests scripts/test_rw3_private_protocol.py --ignore=services/health-server/tests/test_rw4_storage.py
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 本轮仅本地隔离容器；Railway HTTPS、额度、卷耐久性及平台清理尚未执行。
  - 进程退出测试证明事务恢复，不等于底层突然断电的完整耐久性证明。
  - 合成私钥只在测试控制器内存使用；不替代 RM3 Mac Keychain 或 RM4 当前签名 iPhone 验收。
  - 镜像/日志/队列可见哨兵扫描不证明平台构建系统无法取得运行密钥；build_isolation_proven 为 false。
---

# RM2 本地密文队列验收

R05–R09、R17 的本地验证通过。独立 relay runtime、受控初始化、签名上传/消费、持久队列及 A1/A2 状态已实现；当前不配置或部署 Railway。[机器可读结果](rm2_queue_results.json)保存镜像 ID、源码 hash 和运行结果，[复跑入口](../deployment/relay_queue_local.md)说明依赖与清理范围。

| 验收 | 实际证据 |
| --- | --- |
| R05 | 实际容器 8080 匿名 healthz 成功；合法 HMAC 上传/查询/领取/回执通过；无鉴权、错角色、跨设备、错误签名、未知路由拒绝；空 query 分隔符也拒绝 |
| R06 | nonce 跨 runtime 重启仍拒绝重放；重复头、时钟超窗、大小/频率超限拒绝；实际请求头/body 期限约 15 秒；31 条慢头下探针仍成功；四任务跨过真实 30 秒响应预算仍占位，第五个 429，任务结束后释放 |
| R07 | 真实子进程在 A1/A2 提交前后退出，分别恢复未提交/已提交状态；同 ID 同字节幂等，不同有效密文 409；丢回包后重试收敛 |
| R08 | 双 claim 只有一个租约；旧租约不能完成新领取；release 在更新前复核有效期；八次失败隔离，受控恢复写审计，不生成 A2 |
| R09 | TTL 与 A2 竞争序列化；提交先成功保留 A2，到期先胜拒绝；跨 sweep 的查询/重投/claim/恢复不会使用过期状态，重复上传不延寿；回执与墓碑到期后删除 |
| R17 | 空卷启动拒绝，显式初始化成功；重复/半初始化/错身份/权限/损坏/第二 runtime 拒绝；四类容量不足拒收，已有未过期件不驱逐；A1 预留回执空间 |
| 撤销与数据保护 | 撤销同事务审计且重启保留；旧 HMAC 不可换 ID/角色复用；过期墓碑去除信封头；正文、私钥与明文 HMAC 未出现在可见队列文件中 |
| 镜像与网络 | 默认阶段为非 root runtime；无 validation/pytest；容器只接 internal 网络，未知出站返回 ENETUNREACH；双栈直连通过；stdout/stderr 均无运行日志 |

专项套件 44 项通过，普通 health-server/RW3 回归 226 项通过。30 秒任务测试使用与 runtime 相同的 RelayApp，在 validation 内设置阻塞任务；runtime 不含延时、时钟或故障控制路由。计时与实际容器边界分开记录，未冒充远端测量。

主要变更在 `relay_config.py`、`relay_queue.py`、`relay_api.py`、`relay_runtime.py`、`relay_admin.py`、专用镜像及测试；旧 runtime 仅提取共用请求头解析器，普通回归通过。独立复审发现的 TTL、探针、凭据轮换和日志证据缺口已修复，并有对应复测。

本次随机创建的容器、卷、网络及临时配置均清理成功；本地 runtime/validation 镜像保留供后续包使用。未接触既有 Railway 资源、真实仓库、HealthKit 或模型凭据。RM2 不替代 RM3 本机入库、RM4 手机保留策略，也不解除 RM5 的远端确认停点。
