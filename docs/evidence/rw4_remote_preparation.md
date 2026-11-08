---
evidence_id: rw4-remote-preparation-2026-11-07
work_packages: [RW4]
checked_at: '2026-11-07T14:19:01+08:00'
code_baseline: 3d96aff8e146de559039db4b26c56c1bbe95b914
worktree_state: dirty
change_manifest: docs/evidence/rw4_remote_preparation_manifest.json
environment: macOS Python 3.12 隔离开发依赖环境；Docker Linux amd64 本地容器；Railway connector 与浏览器只读核对
data_class: 临时合成仓库、随机测试凭据；模型调用 0
commands:
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make health-server-check
    result: PASS
    exit_code: 0
  - command: make rw3-private-check
    result: PASS
    exit_code: 0
  - command: make rw4-local-check
    result: PASS
    exit_code: 0
  - command: make rw4-remote-images
    result: PASS
    exit_code: 0
  - command: python3 scripts/rw4_image_check.py --report docs/evidence/rw4_remote_images.json
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅指本地镜像与接入适配、本地合成回归、平台只读核对；RW4 整包仍为 PARTIAL。
  - PR #16 尚未合并。本分支包含该修复；发布须固定最终审核提交并重建产物。
  - 一次性新卷初始化工具尚未实现；Railway sealed 注入、实际卷权限、重部署和平台删除没有本轮远端证据。
  - 未升级套餐、发布镜像或创建配置部署 Railway 资源；未执行当前签名 iPhone、真实数据或模型验收。
  - 本轮未重跑完整 SQLCipher pytest 套件、iOS 与 OpenClaw 单元套件；存储和这些模块实现未修改。实际 SQLCipher 端到端合成链路已重跑。
  - 普通回归有一条上游 Starlette/httpx 弃用提示；无失败或跳过。
---

# RW4 本地镜像与远端准备验收

本轮先确认 [PR #15](https://github.com/shuanzi/OpenHealthAgent/pull/15) 已合并为 b52c423，并把主工作区 main 快进到该提交；工作区干净且与 origin/main 一致。[PR #16](https://github.com/shuanzi/OpenHealthAgent/pull/16) 仍为 OPEN。为保留该修复，从其 3d96aff 建立独立 worktree OpenHealthAgent-rw4-remote-prep / codex/rw4-remote-prep，未自动合并 PR。

## 完成内容与文件

- 新增 [integration Dockerfile](../../deployment/railway/rw3-private/Dockerfile)及其构建 allowlist，只复制 sender、receiver、protocol 三个文件。普通 Compose 运行改用该镜像，不再依赖源码挂载；故障脚本只在 faults overlay 单独挂载。
- [protocol](../../deployment/railway/rw3-private/protocol.py) 使用 Railway 私网域名，本地网络增加对应 alias；[receiver](../../deployment/railway/rw3-private/receiver.py) 双栈监听。新增 IPv4/IPv6 实际 HTTP 用例，两个入口的未签名请求均返回 401，保留 HMAC 边界。
- [Makefile](../../Makefile) 增加 rw4-remote-images，本地构建 server、worker、integration 三个镜像；[镜像检查器](../../scripts/rw4_image_check.py) 校验非 root UID、SQLCipher、worker 入口和 integration 精确文件集合及 SHA-256。检查时无网络、无挂载、只读文件系统、不注入运行凭据。
- 更新 RW3/RW4 合成脚本的构建范围；补充[远端准备说明](../deployment/rw4_remote_readiness.md)、runbook、导航和状态。完整变更摘要见[manifest](rw4_remote_preparation_manifest.json)。

## 实际运行结果

| 验证 | 观测 |
| --- | --- |
| 普通 Python 3.12 开发入口 | 226 项通过，含新增两项双栈拒绝用例；依赖仅 requirements-dev.txt |
| RW3 私网投递 | receiver 离线后队列跨 server 重启保留，3 次尝试得到 1 条收件；sender 在收件提交后被终止，后继重新领取，2 次尝试仍只有 1 条收件 |
| RW3 失败隔离 | 3 次尝试耗尽后下一事件正常投递；4 份报告、8 条 consumed；公网 dispatch/summary 为 404，私网 JSON 与 Markdown 一致 |
| RW4 加密链路 | 合成签名上传后 report=1、ack=1、私网 receipt=1；receiver 的 Markdown 留存数为 0 |
| RW4 持久拒绝与删除 | 重启后拒绝重放、保留批次幂等；device/reader/worker 撤销生效；公私网边界、离线仓库删除和重试通过 |
| 实际密码库 | SQLCipher 4.20.0 community / OpenSSL 3.6.0，temp_store=2 |
| 本地构建产物 | 三个 Linux amd64 镜像构建成功，三个独立检查容器全部 PASS、UID=10001；检查器另行运行并保存脱敏 JSON |

构建及检查入口分步执行：先运行三项构建，再加入并单独运行检查器；最终 Makefile 将两步串联，任一步失败都会返回非零。可核对的本地 image ID 和 integration 文件摘要见[镜像回执](rw4_remote_images.json)。这些 ID 不等于 registry digest，published=false；镜像仍仅存本机。

RW3/RW4 合成脚本已清理各自临时容器、网络和卷。只读平台核实了原 synthetic 的两个服务、单个卷及域名配置；两服务均为 SUCCESS，没有待应用变更。未读取平台变量值，未写入配置。

文档检查通过：108 份 Markdown、563 个本地链接、15 对镜像；33 项检查器测试及 P0/P6 静态门槛通过。该结果不替代业务或发布验收。

## 未完成与停点

GitHub 仓库为 PRIVATE。当前账号仍为 Trial；官方文档要求私有镜像使用 Pro，因此远端需先选择套餐路线。只读费用快照、官方出处、6 小时 / $1 用量预算建议及执行顺序统一维护在[远端准备说明](../deployment/rw4_remote_readiness.md)，本报告不把规划预算当作已生效限额。

Railway 新卷权限还需本地模拟并实现受控一次性初始化；现有 RW2 脚本只处理子目录，不能直接用于在卷根写锁和身份标记的 RW4。sealed 注入、真正的重部署和平台删除、当前签名 iPhone 验收仍待完成，故 **RW4 整包未通过**。

本次没有公开源码或镜像，没有部署 Railway、调用模型、读取真实 HealthKit 或扩展 RW5/RW6；D3 继续暂缓。此前验收与 manifest 保留历史值。
