---
evidence_id: rm5-iphone-manual-entry-2026-11-12
work_packages: [RM5]
checked_at: 2026-11-12
code_baseline: 3ddd6e7f90dc65066540cc62b3cbd7a298cda01c
worktree_state: dirty
change_manifest: rm5_iphone_manual_entry_manifest.json
environment: macOS, Xcode 27.2, signed physical iPhone iOS 18.7.7
data_class: synthetic
commands:
  - command: python -m pytest scripts/test_rm5_iphone_core.py scripts/test_rm4_iphone_lifecycle.py scripts/test_rm_core_session.py
    result: PASS, 39 tests and 20 subtests
    exit_code: 0
  - command: xcodebuild build-for-testing iPhoneOS with isolated signing configuration
    result: PASS
    exit_code: 0
  - command: rm5_iphone_core configure --mode prepare --physical-prepare; xcodebuild testRM5NativePreparation; fetch and report
    result: PASS, 55.483 seconds, public input only, no activation, cleanup PASS
    exit_code: 0
result: PARTIAL
limitations:
  - Offline physical preparation does not prove HTTPS or A1/A2 business completion
  - User must enter the complete one-time credential and confirm before submit
  - Current remote window and its final cleanup are reported separately
---

# RM5 真机输入与控制命令修复

本轮实体 iPhone 已进入原生配对，并核对 Mac 指纹、生成自己的公开身份。旧入口在后台 XCTest runner 写剪贴板时返回 `PBErrorDomain 11`，没有进入上传。前台 runner 的公开哨兵试验也未满足可靠前台状态条件，未将此路径用于真实凭据。失败试验已执行本轮 App scope 清理；不将清理成功当作核心通过。

既有 XCTest 活动中，SecureTextField 的 `typeText` 仍可能记录输入前缀，因此最终入口采用用户直接输入原生 SecureField。runner 只接收公开 `activate` 和 `submit` 控制命令，不读取、传输、打印或复制实际 HMAC。用户输完后确认，主机才发 `submit`；不能用保存按钮启用来判断完整输入，因为首个字符就可能使按钮启用。产品 App、协议和鉴权实现均未修改。

同时修复控制命令文件的消费竞态：runner 先原子写入同 session、同动作的无秘密消费回执，再删除命令文件。`devicectl copy` 若在消费删除后返回失败，主机只在回读到匹配回执时认可投递；真实失败继续抛出，不自动重发。消费回执不代表业务成功，完整阶段顺序和实际退出码仍决定结果。

增加 `--physical-prepare`，用签名/profile/目标设备和空 scope 门禁在真机跑离线 `.invalid` 预演。此次 1 项真机准备测试通过：公开指纹、原生身份、公开输入、保存前停止及本机清理；`phone_https` 和 Mac/worker 明确 NOT_RUN。19 项入口校验加 20 项已有规则校验通过，独立只读复审无剩余阻断。

Railway 正在已授权的独立 6 小时／$1 窗口内，业务 runtime 固定为 PR #34 合并提交。初始化及公网/私网门禁已有单独原始证据，但本记录只判定原生入口修复。完整 RM5 继续 PARTIAL；异常与恢复按用户要求后置，零模型调用，原 RW2 不变。
