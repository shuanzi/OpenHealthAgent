---
evidence_id: railway-dual-entry-docs-2026-11-04
work_packages:
- DOC-RW-DUAL
checked_at: '2026-11-04T21:39:47+08:00'
code_baseline: eb35884d7590a0af5059c2d9db69a4e867c533aa
worktree_state: dirty
environment: macOS；/tmp/openhealthagent-docs-venv；仅文档验证
data_class: 仓库文档与源码元数据；不读取真实健康数据，不运行模型
commands:
- command: make docs-check
  result: PASS
  exit_code: 0
- command: make contract-mirrors
  result: PASS
  exit_code: 0
- command: git diff --check
  result: PASS
  exit_code: 0
- command: git diff --exit-code HEAD -- services packages apps contracts fixtures source_decisions mvp_task_package/contracts mvp_task_package/fixtures mvp_task_package/phases scripts Makefile requirements-dev.txt 'docs/evidence/d0*'
  result: PASS
  exit_code: 0
result: PASS
limitations:
- T01–T26 是后续运行验收定义，本次均未执行，不代表 RW0–RW6 完成。
- 未运行业务 E2E、容器、iOS、真实设备或云端部署验证。
- 仅阅读 Railway 官方公开文档；未查询账号/资源，未创建、配置、部署或删除资源。
- header 解析层期限、双监听运行时和共享资源控制仍需 RW0/RW1 实现验证；真实数据/模型仍在后续范围。
- D3 暂缓；本次不提交 commit、PR 或推送。
change_manifest: docs/evidence/railway_dual_entry_design_manifest.json
---
# 单体双入口技术文档更新验收

本次文档交付满足用户要求。分支为 `codex/railway-dual-entry-design`，从 PR #10 合并后的 `eb35884` 创建；变更尚未提交。manifest 固定本次文件快照，后续提交状态以 Git 为准。当前停点仍为汇报并等待确认，不能自动进入 RW0。

## 完成内容与变更文件

| 产物 | 本次变更 |
| --- | --- |
| [ADR 0002](../decisions/0002-railway-dual-entry-monolith.md) | 记录已认可的双入口拓扑、替代范围与 docs-only 授权；ADR 0001 增加后继指引 |
| [部署方案](../railway_deployment_plan.md) / [技术设计](../railway_technical_design.md) | 2 服务＋1 Volume；公共与内部独立路由；共享业务、一次初始化、故障联动及公网入站控制；保留单体风险与实施前门槛 |
| [实现方案](../railway_implementation_plan.md) | 移除独立 ingress 文件规划，补双应用/运行协调器/准入修改点；保留 T01–T22 ID 并补 T23–T26 |
| [RW0–RW6](../../mvp_task_package/post_p6/railway/README.md) | RW0 控制与合同、RW1 本地两容器、RW2 远端双入口验证；后续包维持公网/私网边界，不提前开放新路由 |
| 导航、STATUS、ARCHITECTURE、catalog | 将当前目标和来源指向新决策；DOC-RW-DUAL 完成与 RW0–RW6 未实施分开记录 |

具体文件列表和 SHA-256 见 manifest。原 confirmed、P0–P6 合同、合同/fixture 镜像、运行时 Skill、业务源码及 D0–D2 历史证据未修改。

## 验证与验收结论

- `make docs-check` 通过：本地链接/锚点、来源分类、状态与证据格式；检查器 33 项测试以及 P0/P6 文档门槛通过。
- `make contract-mirrors` 通过：10 对合同/fixture 镜像一致。
- `git diff --check` 与受保护路径无差异检查通过。
- 人工核对当前目标文档：没有残留“部署 3 服务/独立 NGINX/health-server 全部私有”的执行指令；历史 MC/D0 资料保持原样。两入口矩阵、域名端口、worker 凭据、单次初始化、超时/重启恢复、RW0→RW1→RW2 停点前后一致。
- Railway target ports、私网与公网限制参考了官方文档，来源链接保留在技术设计；没有用文档能力说明替代真实部署证据。

上述 PASS 仅为文档交付和检查结果。T01–T26、RW0–RW6 运行验证均未执行；未运行完整业务回归，本次也不修改业务或验证脚本。

## 未完成项与禁止范围

待确认开始后，RW0 须确定 header 解析层控制的实际实现，RW1 验证双监听/共享资源/鉴权，RW2 才创建并验收合成环境。分钟级平台超时不能直接替代原 15 秒 header 门槛；单体没有独立代理的进程隔离。这些已明确为后续实施条件，不构成本次文档缺失。

未开始 Railway 实施，未创建资源或产生部署动作；未引入真实健康数据、模型请求、D3 迁移、发布或第三方通知。RW2 后仍需停下汇报，RW3–RW6 不自动进入。
