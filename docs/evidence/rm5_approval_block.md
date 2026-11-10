---
evidence_id: rm5-approval-block-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T22:41:00+08:00'
code_baseline: 0aba52246b8ae7cb339cc722ce2667d282c8c387
worktree_state: dirty
change_manifest: docs/evidence/rm5_approval_block_manifest.json
environment: Railway Trial；独立 RM5 synthetic 环境；GitHub 安装设置；Mac 原生 Keychain
data_class: 一次性合成配置；健康批次上传 0；业务模型调用 0
commands:
  - command: GitHub App 单仓库安装范围回读；固定提交 connect_service_source 暂存
    result: PASS
    exit_code: 0
  - command: Railway accept_deploy；用户具体确认后再次调用
    result: FAIL
    exit_code: 1
  - command: Railway list_deployments / describe_service / get_staged_changes
    result: PASS
    exit_code: 0
  - command: rm5_remote_session cleanup；原生条目删除后读回 missing
    result: PASS
    exit_code: 0
  - command: GitHub 卸载本轮 Railway App；刷新安装列表
    result: PASS
    exit_code: 0
  - command: Railway delete_domain（本轮域名）
    result: FAIL
    exit_code: 1
  - command: environmentStageChanges merge=false 空补丁；回读零暂存变更
    result: PASS
    exit_code: 0
  - command: make docs-check；git diff --check
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 用户已授权，部署仍被连接器审批拒绝；没有构建、初始化或远端业务验证。
  - 云端资源删除仍被审批拒绝，清理 PENDING；已请求用户手动删除独立项目。
  - 撤回当前变量不证明平台历史变量、副本或日志已物理擦除。
  - 用量为延迟快照，不是最终账单；没有平台预算硬上限。
---

# RM5 部署审批阻断与清理续报

本轮仍未部署。用户已明确批准初始化及后续验收，但连接器两次拒绝 `accept_deploy`；第二次发生在具体确认之后。不能把此结果解释为用户未授权，也没有证据认定是应用逻辑、构建失败或 Railway API 权限错误。精确返回仅为 **“Cancelled — the user did not approve this action. No changes were made.”**。

本报告接续[资源准备记录](rm5_remote_setup.md)，不覆盖其历史结论。[脱敏结果](rm5_approval_block_results.json)保存资源范围、读回状态与待清理项。M01–M11 仍未远端执行，RM5 不满足整包验收。

## 已完成核对与撤回

- GitHub 的 Railway App 安装实际只选中 `shuanzi/OpenHealthAgent`，没有授权全部私有仓库。连接源码成功暂存为审核提交 `7f92ccb774c8dbd633fe9301ae08a9ee0b15f294`；固定提交状态下不会自动跟随分支。
- 初始化配置核对到本轮 project/environment/service/volume 及新合成 scope，默认 Dockerfile 产物为 runtime，初始化命令不监听 HTTP。但审批未放行，不能宣称镜像已构建、初始化成功或非 root 服务已运行。
- 本地会话正常执行 `cleanup`，五类原生 Keychain 测试条目删除后均读回 missing，合成目录及配置文件已清理。会话结果是 `INCOMPLETE`，主流程退出码 1；这表示验收未运行，清理本身为 `PASS` 且无清理错误。
- 本次新增 Railway App 安装 `180530072` 已卸载；刷新 GitHub 安装列表后该项消失，其他三项原有安装仍在。未修改已有账号授权、开发签名或其他仓库。
- 未提交的源码、公钥/HMAC 配置及新 scope 参数已撤回。回读零暂存变更，relay 无源码仓库/提交绑定、无 `OHA_RELAY_CONFIG`，probe 无业务配置；两服务 latestDeployment 均为空。

未通过 CLI、浏览器或其他接口执行被拒绝的部署或资源删除。撤回暂存配置只取消待部署内容，不启动构建、不删除云资源。平台历史副本是否保留未知。

## 云端资源仍待清理

在用户再次确认清理权限后，本轮 `delete_domain` 仍收到同样审批拒绝，域名读回仍存在。未继续用删除整个服务/项目的方式绕过这次拒绝。当前保留范围为：

| 资源 | 可观察状态 |
| --- | --- |
| 独立项目 `openhealthagent-rm5-synthetic` | 保留；环境 `synthetic` |
| `relay` / `rm5-probe` | 两个空服务；没有 deployment；无待提交变更 |
| `relay-queue` | 新建 500 MB 卷仍挂载配置在 `/data`；应用从未启动，未执行队列初始化 |
| `relay-synthetic-1121.up.railway.app` | 仍预留；无已部署后端 |

已请求用户在本轮[独立项目](https://railway.com/project/d00bdc8d-1588-435f-89c0-5d592776e47e)手动完成删除；最终必须读回项目/资源状态后才能记清理通过。原 6 小时窗口截止仍为 **2026-11-10 23:52（Asia/Shanghai）**，不因审批等待自动延期。不能宣称资源已回收，也不能承诺平台底层立即物理擦除。

22:35 左右读取的新项目用量约 **$0.000000669**，仅空卷计量，CPU/内存/出站为零；这是延迟快照。业务模型调用 0，健康批次上传 0。原 RW2 的两项 SUCCESS deployment ID、卷、域名及零暂存变更与执行前基线一致；未重新运行其业务链路。

## 恢复条件

先完成云端资源清理并排除审批通道问题，再安排新的受限验收窗口。当前本地 scope 已销毁、GitHub 临时安装已撤销，不能直接点击旧配置部署；下轮须按既定计划重新生成一次性 scope、刷新配额/余额和审核提交，并保留必要的具体授权。合成数据、零模型调用、正式构建隔离目标以及 iPhone 首次解锁前/Mac 睡眠暂缓边界不变。

本次只更新状态、分类及验收证据，不改业务代码或合同。`make docs-check` 通过：143 份 Markdown、867 个本地链接、18 对镜像、21 个工作包，检查器 33 项测试及 P0/P6 文档门槛通过；`git diff --check` 通过。文档检查通过不代表远端验收通过。
