---
evidence_id: rm5-railway-volume-gate-2026-11-11
work_packages: [RM4, RM5]
checked_at: '2026-11-11T23:27:39+08:00'
code_baseline: 7f92ccb774c8dbd633fe9301ae08a9ee0b15f294
worktree_state: dirty
change_manifest: docs/evidence/rm5_railway_volume_gate_manifest.json
environment: 独立 Railway Trial synthetic 项目；USB 实体 iPhone XS Max、独立签名合成 App；Mac Aqua 会话
data_class: 合成数据、一次性密钥；手机健康批次上传 0，业务模型调用 0
commands:
  - command: Xcode build-for-testing / test-without-building 与 devicectl（独立签名 App）
    result: PASS
    exit_code: 0
  - command: 控制台提交后回读 deployment meta 和启动日志
    result: FAIL
    exit_code: 1
  - command: Railway serviceInstanceDeployV2 显式 commitSha、两次只读探针与部署日志回读
    result: PASS
    exit_code: 0
  - command: 端侧合成 scope 清理、Railway 项目删除及 GitHub 安装列表回读
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - Xcode 仅通过 C01 的准备部分及清理，未激活上传；其退出 0 不代表 C01–C06 通过。
  - 远端只读探针验证固定提交及挂载布局；未通过 G02 初始化，也未开放公网业务或执行 G03。
  - 仅确认项目已进入平台删除流程；卷最终回收、物理擦除及最终账单未核实。
---

# RM5 真机准备与 Railway 卷门禁

按[核心业务验收计划](../deployment/relay_core_acceptance.md)执行本轮独立合成窗口。首次提交配置后，部署元数据记录的是 `main@540f06b`，而应用前的暂存配置和应用后的服务配置都显示审核提交 `7f92ccb`。发现偏差后取消了该部署，回读状态为 `REMOVED`。启动日志曾记录挂载和初始化器拒绝，没有初始化成功标记。该次部署不计入固定提交验收。

使用 Railway [显式提交部署接口](https://docs.railway.com/integrations/api/manage-services#deploy-a-service)的 `serviceInstanceDeployV2(commitSha: ...)` 对同一服务运行了两次短时探针。部署元数据和容器内 `RAILWAY_GIT_COMMIT_SHA` 都确认实际提交为 `7f92ccb`。两次探针只读、无监听、无业务请求；HTTPS 域名仍指向未监听端口。

| 类别 | 本轮结果 |
| --- | --- |
| 核心业务功能 | C01 准备部分 PASS：Apple 原生 XCTest 在独立签名真机 App 核对配对指纹并生成公开身份；Mac 用对应一次性密钥初始化独立 SQLCipher。未激活上传或生成健康批次。C02–C06 NOT_RUN，实体 HTTPS 闭环 PARTIAL；既有本地 PASS 保留。 |
| 安全门禁 | G02 阻断：探针确认项目、环境、服务、卷 ID 和 `/data` 均符合 allowlist，root 身份及目录权限符合预期，sealed 合成配置可解析。实际卷为 ext4，`/data` 唯一条目是空的 `lost+found`，没有队列数据库或初始化标记。固定 SHA 的初始化器及队列初始化均要求目录没有任何条目，因此不放行。 |
| 异常与恢复 | 用户要求后置，未执行。真机首次解锁前和 Mac 睡眠继续暂缓。 |
| 运维与清理 | 真机清除本轮配对草稿，Outbox 和 checkpoint 无条目；Mac 测试密钥删除后回读不存在，测试仓库及含密钥的配置已移除。独立项目删除请求已生效为不可正常访问，服务和卷保留删除期元数据。GitHub 临时单仓库安装已从列表消失，原三个安装保留。原 RW2 回读仍是两个 SUCCESS 部署、一个卷、无暂存变更。项目用量快照只返回磁盘计量，最终账单待核实。 |

初始化器对挂载根目录的非空拒绝属于平台布局差异，不是手机、HMAC 或业务处理失败。本轮没有删除 `lost+found` 或绕过初始化检查。后续建议把队列置于卷内专用空目录，继续校验挂载点、实际资源 ID、目录所有权、拒绝符号链接及一次性初始化；在合成 ext4 布局上验证后，用新的审核 SHA 和显式 SHA 部署接口重新验收。此轮不改运行时代码，也未重建或再次部署业务服务。

