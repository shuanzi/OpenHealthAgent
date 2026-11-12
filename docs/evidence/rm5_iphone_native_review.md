---
evidence_id: rm5-native-entry-review-2026-11-12
work_packages: [RM5]
checked_at: 2026-11-12
code_baseline: d7de2e79e8ec20c36b3611bf1dae5442186410e5
worktree_state: dirty
change_manifest: rm5_iphone_native_review_manifest.json
environment: macOS, Xcode, iOS 26.4 simulator, signed iPhoneOS products, physical iPhone read-only preflight
data_class: synthetic
commands:
  - command: python -m pytest -q scripts/test_rm5_iphone_core.py scripts/test_rm4_iphone_lifecycle.py scripts/test_rm_core_session.py
    result: PASS, 35 tests and 16 subtests
    exit_code: 0
  - command: XcodeBuildMCP test_sim testRM5NativePreparation
    result: PASS, 1 native preparation test; no HTTPS activation
    exit_code: 0
  - command: XcodeBuildMCP test_sim testRelayCoreStatesAndSyntheticOnboarding
    result: PASS, 1 normal-state UI test, 3 relay states
    exit_code: 0
  - command: xcodebuild build-for-testing iPhoneOS and validate_products
    result: PASS, two isolated signed products and profiles cover selected device
    exit_code: 0
  - command: rm5_iphone_core.empty_scope physical device; native Mac Keychain create/load/delete
    result: PASS, device connected and scope empty; temporary key absent after cleanup
    exit_code: 0
result: PARTIAL
limitations:
  - Physical HTTPS, relay persistence, Mac/A2 and worker are not exercised by this preparation
  - UI fixtures prove selectors/state rendering, not network or batch delivery
  - Business exception/recovery tests remain deferred
---

# RM5 原生入口审查与恢复预检

用户确认恢复独立 6 小时／$1 窗口后，先审查原生入口，再合并冻结 SHA。此前[本地准备记录](rm5_iphone_native_entry.md)保留，不把当时的模拟器预演升级为实体 HTTPS 通过。

独立只读 reviewer 发现四项真实阻断，已最小修复并复审确认无剩余阻断：

- 原生测试误读仅直连模式存在的 `local-pending-value`。为已有中转计数提供可访问标识，明确容器的 accessibility containment；测试读取待上传/等待 Mac/需处理三项，A1 要求等待 Mac 大于 0，A2 要求三项归零。正常三状态 UI fixture 已验证，不改展示内容。
- 删除本机数据可能保留正常“暂停”偏好。成功配对后经已有“恢复同步”按钮继续，不删除偏好或修改产品逻辑。
- 真机清理后保留正常空目录。预检明确递归，只允许已知空 `outbox`、`relay-outbox`、`relay-checkpoints`，拒绝业务文件、未知目录、符号链接与缺失属性，不要求卸载 App。
- HTTPS 已启动但 A1 尚未观测时不能记 NOT_RUN。新增 `https_started` 阶段和纯报告测试，区分尚未启动与已启动未完成。正常 A1/A2 阶段保留 XCTest 截图 attachment，仍须独立核对 Outbox 文件元数据。

本次 15 项入口检查及 20 项已有签名/报告规则检查通过；没有运行生命周期、睡眠或断网等设备异常测试。原生准备通过；首次新增计数 fixture 暴露 SwiftUI 父级标识传播，补 containment 后三状态验证通过。最终 iPhoneOS 构建和两个 profile 校验通过。真机开发连接重新建立，递归空 scope 预检通过；Mac 原生 Keychain 创建/读取/删除一次性条目并确认不存在。

平台只读预检显示 Trial 有效、剩余约 $4.7716 / 22 天。实际项目配额 2、当前有效 1；每项目 5 服务/3 卷、卷上限 500 MB，域名 2、Edge Rules 0。两项旧 RM5 项目均有删除标记、不计有效项目，但不据此宣称卷物理回收或最终账单已结算。workspace hard limit 仍未设置，本轮 $1 是操作预算，不是已配置的平台硬停机线。以上信息在首次创建资源前再次核对；此记录阶段未创建任何资源。

核心远端仍 NOT_RUN，RM5 PARTIAL。接下来在 PR 审查通过并合并后固定实际 SHA，按已授权范围推进；只有首次创建本轮云资源才开始 6 小时窗口。异常与恢复继续后置，原 RW2 不动。
