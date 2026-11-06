---
evidence_id: rw1-local-synthetic-2026-11-06
work_packages: [RW1]
checked_at: '2026-11-06T16:15:34+08:00'
code_baseline: 4d1cd843bca02135b180c810bb078ddca198cffe
worktree_state: dirty
change_manifest: docs/evidence/rw1_manifest.json
environment: macOS arm64、OrbStack、Docker Engine 29.8.2、Compose 5.5.0、linux/amd64 容器、Python 3.12.13、Node 24
data_class: 仓库合成 fixture、每轮新建的测试卷和随机凭据
commands:
  - {command: 'make railway-core-check', result: PASS, exit_code: 0}
  - {command: 'python -m pytest services/health-server/tests -q', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health test', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health run check', result: PASS, exit_code: 0}
  - {command: 'make docs-check', result: PASS, exit_code: 0}
  - {command: 'make contract-mirrors p6-check', result: PASS, exit_code: 0}
  - {command: 'python scripts/p4_acceptance.py', result: PASS, exit_code: 0}
  - {command: 'python scripts/p6_e2e.py', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 本轮覆盖 RW1 本地与构建项。真实 Railway 域名、Edge、探针、卷权限、重部署与费用属于 RW2。
  - 使用合成 HTTP 客户端。iOS Simulator、签名真机和真实 HealthKit 数据未测。
  - 出站观测覆盖服务端 Python socket、worker 的 fetch 和本次合成业务路径。
---

# RW1 本地合成验收

完整的 `make railway-core-check` 已在宿主机和两个 Linux/amd64 容器间跑通。宿主机可提交签名上传，私有入口继续只服务于内部网络。服务重启后，合成仓库中有 4 个批次，待处理事件为 0。RW2 的真实平台验证单列在[工作包状态](../STATUS.md)。

## 如何复现

在仓库根目录使用项目 Python 开发环境运行 `make railway-core-check`。需要可运行 linux/amd64 镜像、支持 Compose `interface_name` 的 Linux 容器运行时。驱动为每次运行创建独立项目、新卷和随机凭据，结束时清理本次资源。只排查容器内部时可运行 `python3 scripts/railway_core_check.py --internal-only`，该模式跳过宿主发布检查，不能用于完整验收。

## 本地网络边界

Docker 29 在本机没有为仅接入 internal 网络的 server 建立可用的宿主映射。经确认，测试用 Compose 为 server 增加一张 bridge，把容器的 `8080/tcp` 发布到 `127.0.0.1` 的动态端口，允许同一台主机并行运行独立验收。worker 仅加入原 internal 网络，靠私有 DNS 访问 `8787`。测试启动脚本把内部监听绑定到该网络的 `private0` 接口，新增 bridge 关闭容器间直连和 IP masquerade。[Compose 配置](../../deployment/railway/compose.synthetic.yaml) · [边界探针](../../scripts/railway_network_checks.py)

| 从哪里发起 | 实际观察 |
| --- | --- |
| 宿主机 → 回环映射 | 匿名 `GET /healthz` 返回 200。新签名上传返回 202，带 query 的签名查询返回 200，缺签和原样重放返回 401。用有效 worker token 请求内部 context 路由仍返回 404。 |
| 新增 bridge → 8787 | 临时客户端直接连接 server 在该 bridge 上的 IP，TCP 连接失败。另从内部网络访问同一 server 的 `/readyz` 得到 200。运行时回读确认仅发布一条回环映射，worker 没有宿主端口。 |
| 两个容器主动出站 | 两个受控进程分别加载与业务相同的测试拦截器，向允许列表外的回环目标发起请求。Python socket 和 Node fetch 分别抛出预定拒绝错误并输出固定标记。正常业务日志没有该标记，私网轮询、报告和 ack 成功。两个故障探针均未向外部系统发包。 |

这些设置只用于本地验收。Railway 的私网与公网映射、TLS、Edge Rules 生效状态及平台探针须由 RW2 在目标环境单独核实。

## 其余验收结果

| 项目 | 行为与证据 |
| --- | --- |
| 启动与就绪（T01、T02、T20、T23） | 镜像内检查缺少挂载、目录不可写、符号链接越界、错误凭据/profile、production 明文和端口相同或被占用，均拒绝启动且无新建 DB。运行中移走测试 DB，两个探针均返回 503；恢复后均返回 200。单元测试另验证任一监听异常退出时会关闭另一口、每次启动只初始化一次。 |
| 双入口与请求限制（T03–T09、T24、T25） | 单元测试比对两张完整路由表。受控客户端直连两个端口，覆盖 mobile 验签与重放、错 token、跨入口和伪造转发头。相同批次重传仍成功，修改载荷返回 409。真实连接验证超长头、15 秒慢头期限、声明长度及分块上传上限。4 个慢上传占满名额时第 5 个请求得到 429，两口探针仍为 200，慢上传最终均为 408。该轮压测后读到 server 的 cgroup 内存峰值 92 MiB，配置上限为 512 MiB。应用层另验证响应超时后实际任务继续占用名额。 |
| 持久化与恢复（T10–T14、T17、T26） | 删除 fixture 留下 tombstone，私有 context 保留部分授权状态。注入报告写库失败时无 insight 或 ack。让报告文件写入失败后强制停止 worker，数据库已有报告但 ack 为零；解除故障后按原租约重领，每个业务事件最终恰有一份报告和一次 ack。公共上传取得 HTTP 100 Continue 后仍可从内部查询 context；向 server 发送 SIGTERM 后完成在途上传，客户端收到 202。原卷重启后重新签名重传同批次，随后新批次入库，积压最终清零。 |
| 客户端、构建与隐私（T16、T18、T19、T21） | 包测试验证精确私有 origin、凭据及重定向约束。两个镜像固定基础 digest，Python 传递依赖校验 hash，构建上下文按服务使用白名单。镜像元数据、构建历史和业务日志通过合成凭据、标识与 payload 标记扫描。worker 使用确定性模板，未配置或调用模型。 |

服务端 201 项测试、Node 包 84 项测试、包语法、合同镜像、文档检查、P4/P6 检查及原本地合成端到端均通过。RW1 此前已在隔离临时 profile 中运行 OpenClaw 2026.6.11 原生插件加载、四个工具和 hook 注册检查。与平台有关的 T15、T22 和其他编号中的远端部分留给 RW2；套餐、付款能力及预算仍待核实。[验收矩阵](../railway_implementation_plan.md#4-验收矩阵) · [RW0 平台基线](railway_baseline.md)
