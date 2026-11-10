---
evidence_id: rm5-remote-setup-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T18:08:18+08:00'
code_baseline: 68a9b8e3dadefebb6ae65dec4048992193711b30
worktree_state: dirty
change_manifest: docs/evidence/rm5_remote_setup_manifest.json
environment: Railway Trial；新加坡；独立 RM5 项目；Mac 原生 Keychain；CLI 5.71.0
data_class: 合成配置与公开哨兵；未上传健康批次；业务模型调用 0
commands:
  - command: Railway workspace/usage 与原 RW2 只读核对
    result: PASS
    exit_code: 0
  - command: Railway create_project/create_service/create_volume/generate_domain；配置 skipDeploys 提交
    result: PASS
    exit_code: 0
  - command: connect_service_source（私有仓库、固定审核 SHA）
    result: FAIL
    exit_code: 1
  - command: 公开 sealed canary 写入、服务名称与普通变量读取对照
    result: PASS
    exit_code: 0
  - command: Railway delete_domain/delete_service/delete_volume
    result: FAIL
    exit_code: 1
result: PARTIAL
limitations:
  - 源码连接被拒，GitHub App 实际读写范围待用户确认；没有构建或 deployment。
  - 删除操作被连接器审批拒绝，新资源仍保留；清理 PENDING。
  - 没有远端业务链路、卷初始化、镜像或 runtime 证据；M01–M11 不得据此标为通过。
  - 用量是当前快照，存在计费延迟；没有平台 workspace hard limit。
---

# RM5 远端资源准备与停点

[连续双批次本地原生补测](rm5_native_multibatch.md)已 PASS，最新审核提交为 `7f92ccb774c8dbd633fe9301ae08a9ee0b15f294`。本轮创建了独立资源并验证公开 sealed 哨兵行为，但没有成功连接源码，尚未构建或部署。[脱敏结果与 ID allowlist](rm5_remote_setup_results.json)记录精确范围。

实际 Trial 余额约 **$4.858917**、剩余 24 天，`me.isVerified=true`；实际项目配额 2、每项目服务 5、卷 3、单卷 500 MB、Edge Rules 0、卷备份 0。新项目配置单副本 relay 0.5 vCPU/0.5 GB、probe 0.25 vCPU/0.25 GB，新加坡；仅 relay 挂新卷，probe 无卷无域名。已配置初始化命令、restart NEVER 和临时 root UID，但无源码与 deployment，初始化未执行，不能宣称非 root runtime 已验收。

## 实际边界与阻碍

Railway 账号显示 GitHub 已连接，但 `connect_service_source` 返回仓库不存在或不可访问。GitHub 配置页显示 Railway App 尚未安装；已将待提交范围限定为 **一个私有仓库**，没有点击 Install & Authorize。实际 App 申请代码、仓库管理、Actions 等读写及账号邮箱读取，不能称为纯只读源码授权，须取得具体确认。

API 暂存返回没有 `isSealed` 字段，不能据此推断密封失败或成功。随后用公开 canary、`skipDeploys=true` 提交：服务变量名存在，普通变量读取接口不返回它，且两服务 latestDeployment 均为 null。此证据仅证明普通读取不可见；sealed 仍向 builds/deployments 提供，平台内部隔离与镜像未检查。

等待授权时，单独远端会话的本地 snapshot 遇到 Keychain -25308 并结束；五类测试 Keychain 条目、仓库、Outbox 与配置清理 PASS。平台旧 OHA_RELAY_CONFIG 已移除，尚未上传合成信封。下一轮必须生成新 scope 与公钥绑定，不能复用失效配置；这不撤销此前完整本地预检的 PASS，也不证明持续 Keychain 可用。

## 清理与费用

为避免空环境等待，已按原授权尝试删除本轮域名、两个服务和新卷。Railway 连接器全部返回 **“Cancelled — the user did not approve this action. No changes were made.”**；读回确认资源仍存在，清理 **PENDING**，没有改走其他接口绕过审批。已请求具体清理确认。

截至 18:08，新项目当前用量约 **$0.000000038**，仅空卷计量；这是延迟中的快照，不是最终账单。不存在运行中的服务或模型调用。原 RW2 的服务、deployment ID、卷及无 staged changes 状态与执行前一致。

本轮窗口起于约 17:52，原 6 小时截止为 **2026-11-10 23:52（Asia/Shanghai）**。后续首先处理权限与待清理资源，不能因暂停默认为获准长期保留。远端 M01–M11、实体 iPhone HTTPS、自然 72 小时/30 天期限、Mac 睡眠和首次解锁前验收均没有新增通过结论。
