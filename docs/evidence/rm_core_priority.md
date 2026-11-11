---
evidence_id: rm-core-priority-2026-11-11
work_packages: [RM3, RM4, RM5]
checked_at: '2026-11-11T10:57:50+08:00'
code_baseline: d67c413724f33c7b81b351265e12b695569be47e
worktree_state: dirty
change_manifest: docs/evidence/rm_core_priority_manifest.json
environment: macOS arm64；Python 3.12；既有签名 Mac helper/worker；iOS 26.4 iPhone 17e 模拟器
data_class: 合成数据；一次性测试 scope；业务模型调用 0；Railway 写操作 0
commands:
  - command: python -m pytest -q -p no:cacheprovider scripts/test_rm_core_session.py
    result: PASS
    exit_code: 0
  - command: swift build --package-path packages/relay-security --scratch-path /tmp/oha-rm5-phone-build --product PhoneSyntheticProbe
    result: PASS
    exit_code: 0
  - command: rm5_remote_session.py --self-test --core-only（两次新输出目录）
    result: FAIL
    exit_code: 1
  - command: xcodebuild test（合成源与正常三态两个 only-testing 条目；模拟器）
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors；git diff --check
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 原生两次均在创建 key 时遇到 -25308，未开始新业务链路；清理 PASS，历史正常链路通过记录未改写。
  - UI 使用正常状态 fixture，不等于实际 iPhone 与 Railway HTTPS 的状态对账；真机 HTTPS 核心项尚未执行。
  - 业务异常与恢复全部用户要求后置；首次解锁前暂缓；RM3/RM4/RM5 完整包仍 PARTIAL。
  - 当前没有手机查看处理结果或分析状态回传功能，本轮不新增产品功能。
---

# 核心业务优先重排与本地验证

已按 2026-11-11 用户要求更新[测试计划](../deployment/relay_core_acceptance.md)、[RM 工作包](../../mvp_task_package/post_p6/relay_mac/README.md)、[远端实施清单](../deployment/relay_remote_synthetic_plan.md)和[状态](../STATUS.md)。正常闭环与安全门禁先行；所有异常与恢复均“用户要求后置”，首次解锁前继续暂缓。实体 iPhone 正常 HTTPS 链路由可选改为核心必测。原 R/M 编号及整包条件保留；未跑项不记通过，不阻塞已完成正常功能的独立结论。

## 核心业务功能

- 合成数据源测试与正常 UI 三态测试共 **2 项通过**：待上传、云端已收件等待 Mac、Mac 已入库；界面明确显示分析更新时间暂不可用，未进入真实 HealthKit 授权。此为模拟器 fixture/合成源证据，不是实体 iPhone 或网络对账。
- `--core-only` 只运行 bounded boundaries、queue、run、snapshot 与 cleanup；A1 保留 Outbox，A2 验证/释放发生在独立 worker 前，随后核对持久确定性结果和完成审计。脚本另外报告核心、安全、后置项与清理；不包含任何恢复必跑条件。其新编排的真实原生执行本轮尚未通过，不能把入口存在当作链路已验收。
- 两次真实原生预检均在 Keychain 创建阶段遇到 **-25308**，一次发生在用户确认 Mac 就绪之后；没有进入新批次上传/入库。未反复要求用户解锁，未进行锁屏、睡眠或重启测试。两次原始脱敏结果保留在[结果文件](rm_core_priority_results.json)，不回填 PASS。
- 已交付本地正常业务继续引用[RM3 主功能](rm3_delivery.md)、[RM4 本地协议](rm4_phone.md)和[原生多批次](rm5_native_multibatch.md)，不重跑其中已通过的恢复场景、不改写报告。当前“完整核心可用”仍缺实体 iPhone＋Railway HTTPS C01–C06。
- 功能缺口：当前 App 没有“查看处理结果”入口，也未接分析完成回传。后台确定性结果存在不等于手机可查看；本轮不新增接口、页面或产品功能。

## 安全门禁

本轮没有改 HMAC/nonce、加密、A2 释放、角色/密钥隔离、公私网或产品代码。既有签名 helper 在沙箱内返回 CSSMERR_TP_NOT_TRUSTED，沙箱外验证通过；原生会话继续使用同源码/hash/entitlement 校验，没有关闭签名检查。随后 Keychain 不可用仍 fail closed，不换文件 key 或明文 DB。

G01–G05 是下次正常公开运行的最小门禁。即时重放/错角色/伪 A2 拒绝继续保留；跨重启持久性、完整压力、长期与底层构建/删除证据按范围分列，不全面前置。sealed 对 builds/deployments 可见和正式构建目标的证据限制保持原结论。

## 后置的异常与恢复

断网重试、前台/重开、进程崩溃/重启、重部署持久性、重复投递/幂等冲突、回执丢失、租约竞争/到期、队列/回执过期重投、容量不足、Mac 睡眠及相关恢复全部“用户要求后置”。本轮均未执行，历史 PASS 仅保留原范围。首次解锁前继续暂缓。核心入口测试中的模拟依赖仅验证测试编排/报告不会错误放行，不是业务故障演练。

## 运维与清理

两次失败预检均正常执行 cleanup，返回 PASS、无 pending errors；没有保留本轮 Keychain 项、仓库、手机批次或凭据配置。构建产物和脱敏结果保留供复跑。没有 Railway 创建、配置、部署或删除动作，原 RW2 未操作；没有云模型或真实健康数据。

只读工具确认卡已在本会话由用户实际点击并返回结果，Railway 权限已恢复“允许读取、写入前询问”。这不证明部署/删除审批已实测；恢复远端还需用户确认新窗口、回读旧卷/余额/配额、原生 Keychain 可用、独立 iPhone 与实际 enrollment、固定审核 SHA/临时单仓库授权及可用的最终提交/清理通道。当前继续保持“暂不重新创建资源或部署 Railway”。

## 变更与验证范围

改动仅包括当前计划/状态/运行说明/导航、测试脚本的核心模式和聚焦测试；历史 evidence 不改写，产品 Sources/HealthBridge 实现不改。最终聚焦检查 **16 项通过**，包括 A2 释放先于 worker、持久结果核对和未跑项目不得误记通过；新增编排用例的第一次运行因测试 fixture 漏设 upload 字段失败，补齐 fixture 后复跑通过，没有改产品代码。文档检查 **146 份 Markdown、901 个本地链接、18 对镜像、21 个工作包**通过，检查器 **33 项**及 P0/P6 检查通过，`git diff --check` 通过。文档检查的 pytest 缓存写入被沙箱拒绝，只影响可选缓存，所有检查仍返回 0。manifest 绑定本轮实际改动。RM3/RM4/RM5 整包均保留 PARTIAL，未触碰真实数据、模型、Railway 部署或新产品功能范围。
