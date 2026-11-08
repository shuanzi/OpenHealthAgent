---
evidence_id: rw4-trial-source-preparation-2026-11-07
work_packages: [RW4]
checked_at: '2026-11-07T23:10:25+08:00'
code_baseline: 23fad417135a8b1c59ed54ab2a007336f2434764
worktree_state: dirty
change_manifest: docs/evidence/rw4_trial_preparation_manifest.json
environment: macOS Python 3.12 隔离依赖环境；Docker Linux amd64；本地无网络运行与临时 root 所有新卷；Railway 仅 connector / 浏览器只读查询
data_class: 合成 fixture、一次性随机测试 key 与独立构建哨兵；模型调用 0
commands:
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make health-server-check
    result: PASS
    exit_code: 0
  - command: make rw4-remote-images
    result: PASS
    exit_code: 0
  - command: make rw4-init-check
    result: PASS
    exit_code: 0
  - command: python3 scripts/rw4_build_isolation_check.py --report docs/evidence/rw4_trial_build_scan.json
    result: PASS
    exit_code: 0
  - command: make rw4-storage-tests
    result: PASS
    exit_code: 0
  - command: make rw4-local-check
    result: PASS
    exit_code: 0
  - command: python3 scripts/rw4_image_check.py --report docs/evidence/rw4_trial_images.json
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅指本地准备范围；未配置或部署 Railway，也没有发布源码或镜像，RW4 整包仍为 PARTIAL。
  - Trial 源码构建例外不满足正式固定 digest 镜像与无密钥构建条件；sealed 会提供给 builds 和 deployments。
  - 本地哨兵扫描不能证明 Railway 构建系统从未取得 key；远端镜像层、平台内部日志/缓存和历史变量保留尚无本轮证据。
  - 实际远端配额、固定 SHA/自动部署关闭、卷布局/权限、重部署及平台删除须在执行阶段另行核实；没有当前签名 iPhone 或真实数据验收。
  - 本次未跑 iOS 或完整 OpenClaw 单元套件，相关源码未修改；独立 worker 已参与合成链路。普通与加密套件各有一条上游 Starlette/httpx 弃用提示，无失败或跳过。
---

# RW4 Trial 私有源码构建本地准备验收

先核实 shuanzi/OpenHealthAgent 仍为 PRIVATE。[PR #16](https://github.com/shuanzi/OpenHealthAgent/pull/16) 已于 2026-11-07T14:19:53Z 合并，main 与 codex/rw4-remote-prep 均快进至上列提交。准备分支原有未提交修改保留；本轮没有强制同步、合并其他 PR 或发布新提交。上一轮[准备报告](rw4_remote_preparation.md)及其 manifest 保持历史值。

## 本轮变更

新增[合成源码构建例外决定](../decisions/0004-rw4-trial-source-build-exception.md)，同步根[合同](../../contracts/post_p6_cloud_storage_security.md)及任务包镜像、RW4 工作包、三份 Railway 方案、存储方案、导航/状态和运行说明。正式目标保留，固定审核 SHA 的 Trial 例外仅用于合成验收；具体配置、预算、资源 allowlist 与清理步骤统一见[执行准备](../deployment/rw4_remote_readiness.md)。

本地实现包括：[默认 runtime Dockerfile](../../deployment/railway/rw4-secure/Dockerfile)、三个严格构建文件白名单、[降权初始化](../../deployment/railway/rw4-secure/init_volume.py)、[初始化检查入口](../../scripts/rw4_init_check.py)及[容器内用例](../../deployment/railway/test-only/rw4_init_cases.py)、[构建扫描器](../../scripts/rw4_build_isolation_check.py)。保留上一轮接入镜像与私网双栈修改。完整未提交文件摘要见[manifest](rw4_trial_preparation_manifest.json)。

文档检查通过：110 份 Markdown、606 个本地链接、15 对镜像、33 项检查器测试及 P0/P6 静态门槛。该结果不替代业务、远端或发布验收。

## 功能链路

- 普通 requirements-dev.txt 环境：226 项通过。
- 完整 Linux SQLCipher validation 套件：242 项通过，包含原 16 项实际加密测试和真实 30 秒超时占额回归，无 skip。
- RW4 本地合成链路：签名上传后 report=1、ack=1、私网 receipt=1；receiver Markdown 留存=0。重启后的批次幂等、防重放和 device/reader/worker 撤销、公私网边界均通过。
- 默认三个运行镜像均构建成功、UID/GID=10001；server 无 pytest、有真实 SQLCipher。校验时无网络、无挂载、只读文件系统；本地 image ID 记录在[运行镜像回执](rw4_trial_images.json)，不作为远端 digest。

## 数据保护行为

新增初始化检查先在旧镜像上失败（缺少受控初始化行为），实现后通过。真实 Docker volume-nocopy 模拟 root:root、0755 挂载；server/receiver 分别创建加密仓库/元数据表，文件和目录由 10001:10001 持有。server 降权后的独立进程能再次打开正确 key 的仓库；空 db/inbox 子目录也可受控接管。两角色重复初始化均被拒绝。

共 **51 项负向路径**验证拒绝且卷内容、所有者、权限保持不变：项目/环境/服务/卷 ID 错误或缺少预期值、错误名称/挂载路径、非 root、危险权限、错误 owner、未知文件、symlink、旧身份、lost+found、只读挂载、没有实际挂载；server 另含错误仓库 UUID、缺 key、明文/production、错误 DB 路径和旧库；receiver 另含关闭 metadata 模式、携带 DB key、旧收件库。另有两个重复初始化拒绝检查。

SQLCipher 链路实际报告 4.20.0 community / OpenSSL 3.6.0，temp_store=2；离线仓库删除与同 ID 重试通过，应用日志未检出测试凭据，Inbox 无健康正文。测试专属容器/网络/卷已清理。平台真实卷、远端重部署和平台删除保留仍未验收。

## 构建隔离的观察与限制

初次哨兵扫描实际失败：原 Docker ignore 重新包含父目录后，凭据形状的合成文件进入 server 镜像层。哨兵只在内存比较，错误输出未包含其值。随后为三个 Dockerfile 加入逐级目录排除和明确文件白名单；修复后重新无缓存构建，扫描全部导出文件层、配置、历史与构建输出，三个镜像均未检出哨兵的原值/base64/hex 表示。3 个跨读取块边界的正控制均检出哨兵。收紧白名单后重新运行镜像、初始化、完整加密套件和合成链路，均通过。

[扫描回执](rw4_trial_build_scan.json)列出三个本地产物 ID 与 20/17/17 个归档文件的扫描计数；该计数包括配置/清单/层，不冒充层数。默认不指定 target 的 server 构建不安装 pytest，运行的 SQLCipher driver 存在；validation 仍通过显式 target 单独验证。

临时上下文、导出包和扫描专用镜像已移除；未执行影响其他项目的全局 BuildKit prune，失败构建的合成哨兵层/构建元数据可能仍在本地缓存。构建哨兵不复用为仓库 key。回执明确 remote_artifacts_checked=false、railway_builder_key_isolation=NOT_PROVEN；本地同源码构建不代替远端产物，也不证明 Railway 构建系统从未取得 sealed key。

## 平台只读核对与停点

本轮只读 Dashboard 显示 Trial、剩余约 $4.96 / 27 天；Plans 为每服务 2 vCPU / 0.5 GB RAM。现有原项目两个服务均 SUCCESS、一个 500 MB 卷，无待应用变更。公开配额与账号读数、执行前待回读条件分别列在[执行准备](../deployment/rw4_remote_readiness.md#2-执行前核对)，未把公开值当作本账号已批准创建的资源。

远端待用户确认的范围为独立项目、4 单实例服务、2 个新卷、固定审核 SHA 的私有源码构建，最多 6 小时 / $1 用量预算及该次 allowlist 资源清理；不触及原 RW2，不升级 Pro，不公开仓库/镜像。当前改动尚待提交审核，发布 SHA 未指定。RW4 继续 PARTIAL，真实数据、当前签名 iPhone、RW5/RW6 和 D3 均未扩展。
