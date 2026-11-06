---
evidence_id: rw0-railway-baseline-2026-11-06
work_packages: [RW0]
checked_at: '2026-11-06T15:32:00+08:00'
code_baseline: 4d1cd843bca02135b180c810bb078ddca198cffe
worktree_state: dirty
change_manifest: docs/evidence/rw0_manifest.json
environment: macOS arm64，Python 3.12.13，Node 24，Railway 连接器只读查询
data_class: 版本化合成 fixture、临时测试凭据和非敏感平台元数据
commands:
  - {command: 'make docs-check contract-mirrors p6-check', result: PASS, exit_code: 0}
  - {command: 'python3 -m pytest services/health-server/tests -q', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health test', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health run check', result: PASS, exit_code: 0}
  - {command: 'python3 scripts/p6_e2e.py', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 套餐、付款能力、预算作用域内的实设限额、区域容量、来源授权和 Edge Rules 规则额度均须在 RW2 获取账户或服务级证据。
  - 本报告覆盖基线和合同。入口实现、宿主端口、真实平台探针和实际费用各有独立验收。
  - Xcode 27.2 可用，但两次 simctl 设备或 runtime 枚举无响应，结束本次探测。没有当前 iOS Simulator 或真机通过证据。
---
# RW0 验收

从已同步的 main 创建开发分支，旧 MC0/MC1 worktree 只读核对。新增[运行合同](../../contracts/post_p6_railway_synthetic.md)及其字节一致的任务包镜像、[平台差异与构建基线](../deployment/railway_baseline.md)、精确 Python 运行时锁。锁定依赖用于 linux/amd64，构建时校验包哈希。首轮使用一个公共监听和一个内部监听，两个端口及数据卷的启动条件均有失败标准。

Railway 连接器的 workspace 和 project 列表一致，个人 workspace 数量为 1，项目数为 0。平台的公网限制与服务级规则配额按官方资料核对。合同保留 15 秒请求头期限，将测量分为容器直连和真实公网两项。资源或权益依赖服务实例的数值明确留到 RW2，RW0 未创建云资源。

修改应用前，服务端 193 个测试、包侧 82 个测试、P6 检查及本地合成端到端运行通过。端到端留下 2 个已持久化批次，最终待处理事件为 0。此处数字针对原有本地入口。RW1 与 RW2 的状态见[当前进度](../STATUS.md)。
