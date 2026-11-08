---
evidence_id: ios-minna-swiftui-2026-11-08
work_packages: [IOS-UI]
checked_at: '2026-11-08T00:33:03+08:00'
code_baseline: 23fad417135a8b1c59ed54ab2a007336f2434764
worktree_state: dirty
change_manifest: docs/evidence/ios_minna_manifest.json
environment: Xcode 27.2 (27B52)、iOS 26.4 Simulator；iPhone 17e 390×844 pt、iPhone SE 3 375×667 pt；本地 ad-hoc 签名
data_class: 显式内存合成 fixture；无真实健康数据、网络服务或模型调用
commands:
  - {command: 'XcodeBuildMCP test_sim: HealthBridge 全量 / iPhone SE 3 / ad-hoc signing', result: PASS, exit_code: 0}
  - {command: 'XcodeBuildMCP test_sim: iPhone 17e 四项定向复测', result: PASS, exit_code: 0}
  - {command: 'XcodeBuildMCP test_sim: SE 三项按钮排版及首次设置复测', result: PASS, exit_code: 0}
  - {command: 'XcodeBuildMCP test_sim: SE 最大字体可视内容复测', result: PASS, exit_code: 0}
  - {command: 'PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -q', result: PASS, exit_code: 0}
  - {command: 'python3 scripts/p5_acceptance.py', result: PASS, exit_code: 0}
  - {command: 'uv run --with markdown-it-py==3.0.0 --with PyYAML --with pytest make docs-check', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 本轮验证 SwiftUI 与既有本地模型接线，不替代当前签名 iPhone、真实 HealthKit 系统授权和 Data Protection 验收。
  - 当前机器仅安装 iOS 26.4 runtime；最低 iOS 17.0 由编译可用性检查覆盖，未运行 iOS 17 模拟器。
---

# HealthBridge 核心页 SwiftUI 落地

后续勘误（2026-11-08）：本报告的合同错误/批次冲突“只提供恢复说明”行为会阻塞失败队列，已在 [PR #17 恢复入口修复](ios_sync_recovery.md)中增加“修复后重试”。下文保留原验收快照，后续结果与 manifest 单独记录。

本次范围为用户选定的 Minna Bank 配色、精简文案和三个核心页，以及首次设置和异常恢复。未修改 HealthKit 读取白名单、网络协议或云端部署。原型通过 pen.dev 读取当前十页节点、文案及色彩变量；没有把画布里的静态数值当作 App 的运行状态。

## 十页对应与功能补齐

| 原型 | SwiftUI 入口 | 功能与必要信息 |
| --- | --- | --- |
| 01 欢迎 `Sycq9` | `OnboardingView` | 开始设置；info 保留自我管理、非医疗诊断、仅读取及发送至用户配置服务的说明 |
| 02 读取范围 `cBYDB` | `HealthSelectionView` | 四类开关、至少保留一类、系统读取请求；info 列出范围和只读边界；请求失败可重试 |
| 03 连接 `RPJUZ` | `PairingView` | 地址、设备标识、SecureField、验证后保存；info 保留地址/凭据规则；错误脱敏；提交后密钥清空 |
| 04 同步 `VBN5B` | 同步 tab / `SyncStatusView` | 手动同步、读取范围入口、上传时间、本地队列与服务队列；没有新鲜服务状态时显示破折号 |
| 05 数据 `BjfLq` | 数据 tab / `HealthDataView` | 四类真实模型状态、调整读取范围；info 明确“已请求”不等于允许，空结果不等于拒绝 |
| 06 设置 `B0yxP` | 设置 tab / `SettingsView` | 暂停、更新连接、数据与隐私；已配对仅表达配置事实，不宣称网络始终在线 |
| 07 离线 `XCc1I` | 同步页 `.network` | 保留本地队列、脱敏错误、重试失败项；旧服务数量不显示成当前的 0 |
| 08 暂停 `X16jap` | 设置暂停 → 同步页 | 停止新采集/上传、保留队列；恢复入口；info 说明已发出的请求可能仍返回 |
| 09 处理中 `P5ZyTe` | 同步页 fresh backlog > 0 | “服务处理中”和待处理数；不能凭上传完成或空本地队列断言服务完成 |
| 10 存储不可用 `TV56C` | `RootView` fail closed | 采集与上传停止；保留数据/重开提示；不提供授权、连接、同步入口 |

原型之外保留现有 RW4 必需功能：设置内“断开同步”和“删除本机数据”；首次设置顶部“本机数据管理”也可进入。确认框明确待上传/失败数据丢失及 HealthKit、云端数据不受影响；断开不代表服务端撤销。清理失败保持暂停、阻止重新连接/同步，允许重新清理。合同不兼容和批次冲突只提供恢复说明，不展示反复提交按钮。

布局保留原型的标题、状态、队列、分组和底部操作顺序。窄屏与大字体允许纵向滚动、队列纵向排列；未将画布的固定高度照搬到运行界面。首次设置中的步骤数字和重复的已连接标签省略，返回、标题与主操作表达进度。

## 样式与交互

- 白底 `#FFFFFF`、黑字/主按钮/导航 `#000000`、次文本 `#5B5B5B`、浅灰区域 `#F4F4F4`、输入边框 `#8A8A8A`。系统字体随 Dynamic Type 缩放。
- 导航选中图标为白色，选中文字为亮黄 `#F5FD50`，未选中为 `#A0A0A0`；未恢复用户已取消的黄色图标。
- info 是可点击的原生 popover，有明确关闭按钮。辅助功能大字体时采用可滚动系统 sheet，避免窄浮层挤压长说明。
- 配对表单和底部操作分区布局，系统键盘收缩可视区域；Next/Done 焦点切换、键盘完成入口、滚动收起键盘。保存与同步期间显示进度并禁止重复提交。辅助功能大字体的主按钮省略装饰图标，完整显示操作文字，并按需换行。
- 重要异常和破坏性确认继续即时可见；没有把操作失败藏入 info。补充规则不再作为各区块常驻教学文案。

原生行为参考 Apple 的 [presentationCompactAdaptation](https://developer.apple.com/documentation/swiftui/view/presentationcompactadaptation(horizontal:vertical:)) 与 [scrollDismissesKeyboard](https://developer.apple.com/documentation/swiftui/view/scrolldismisseskeyboard(_:))。

## 状态接线与验证范围

`AppModel` 发布授权、配对及同步忙碌状态；选择集合先持久化再更新界面；同步期间不允许重复授权、配对或修改读取集合。`SyncCoordinator` 成功读取服务状态后才标记其新鲜度，暂停启动也读取本地队列数。已有 Outbox、Keychain、清理器和协议路径保留。

生产数据页只显示当前模型实际提供的状态。现有 HealthKit 采集链路未将逐组查询结果回传到 UI，因而正常生产界面可能继续显示“已请求读取”；本次没有用请求成功伪造“有可见数据”。可见/不可见状态由显式合成 fixture 覆盖，不代表已完成真机观察。

测试 fixture 使用独立内存存储，能完成首次设置、配对、同步、暂停、重试与清理的状态转换。合成运行不访问 HealthKit、Keychain、文件队列或远端服务；既有安全单元测试另在临时文件和模拟器 Keychain 上执行。

## 运行结果

iPhone SE 3 全量 **178 项通过（161 单元、17 UI）**，无失败或跳过。iPhone 17e 的初次全量结果为 176/177；唯一剩余失败是测试在配对 sheet 关闭前访问后方设置页，改为等待按钮可交互后，相关连接、取消删除、暂停恢复及状态新鲜度共 **4 项复测通过**。SE 截图发现大字体按钮截断，改为大字体优先完整文字后，首次设置、大字体核心页和键盘流程 **3 项复测通过**；进一步按实际可视区滚动核对数据末行 **1 项通过**。

P5 静态验收通过，安全扫描器 **62 项回归通过**。文档校验通过：107 份 Markdown、567 个本地链接、15 对镜像；检查器 33 项测试及 P0/P6 静态门槛通过。最初关闭签名时，既有 Keychain 用例报 `-34018`；改用模拟器 ad-hoc 签名后已在全量运行通过。没有把环境失败记为业务通过。最终仅保留既有 HealthKit 测试构造器的弃用警告，没有本次键盘布局警告。

| 验证 | 实际覆盖 |
| --- | --- |
| 首次设置 | welcome info → 至少一类选择 → 读取请求 → 地址/设备标识/密钥 → 验证 → 同步 → 数据页；请求失败与部分请求仍阻止提前同步 |
| 核心操作 | 三 tab、读取范围直接入口、原生 info 关闭、修改/新增读取分组、更新配对、取消删除、断开后重连、删除失败暂停后重试 |
| 同步状态 | 离线保留 3 个本地批次、重试收敛到 0、服务处理中 3 个任务、暂停/恢复、旧服务计数失效、同步进度、400/409 类终止错误、存储不可用 fail closed |
| 小屏与大字体 | SE 375×667 pt；默认字号及 `UICTContentSizeCategoryAccessibilityXXXL`；正文可滚动到最后一组，主操作与三项导航可点，info sheet 可关闭 |
| 键盘与安全区 | 非密钥输入截图显示系统键盘；测试断言主按钮完全位于窗口内且底部不超过键盘顶部，完成输入/提交后可到达结果；安全区域由 SwiftUI 系统布局管理 |
| 常规尺寸 | 17e 390×844 pt；核心页、原生 popover、暂停反馈、更新连接与取消清理；截图核对导航图标和文字颜色 |

机器可读汇总及 `.xcresult` / 日志位置见[测试结果](ios_minna_test_results.json)。完整测试包保存在本机 `/tmp/healthbridge-minna-final-se.xcresult`；补测包分别为 `/tmp/healthbridge-minna-17e-recheck.xcresult`、`/tmp/healthbridge-minna-se-typography.xcresult`、`/tmp/healthbridge-minna-se-visible-content.xcresult`。

重跑方式（使用当前已安装的模拟器名称）：

```bash
xcodebuild test \
  -project apps/ios-healthbridge/HealthBridge.xcodeproj \
  -scheme HealthBridge \
  -destination 'platform=iOS Simulator,name=HealthBridge Small iPhone' \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=-
```

## 实际运行截图

以下均为合成数据；常规页来自 17e 定向复测，小屏最大字体图来自最后的排版/可视区复测。

| 常规页面 | SE 小屏与最大字体 | 异常状态 |
| --- | --- | --- |
| [同步](assets/ios-minna/sync-17e.png) | [最大字体同步](assets/ios-minna/largest-sync-se.png) | [离线](assets/ios-minna/offline-se.png) |
| [数据](assets/ios-minna/data-17e.png) | [最大字体数据末行](assets/ios-minna/largest-data-se.png) | [暂停](assets/ios-minna/paused-se.png) |
| [设置](assets/ios-minna/settings-17e.png) | [最大字体设置](assets/ios-minna/largest-settings-se.png) | [处理中](assets/ios-minna/processing-se.png) |
| [原生 popover](assets/ios-minna/info-17e.png) | [最大字体 sheet](assets/ios-minna/largest-info-se.png) | [存储不可用](assets/ios-minna/unavailable-se.png) |
| [小屏键盘](assets/ios-minna/keyboard-se.png) | [最大字体键盘](assets/ios-minna/largest-keyboard-se.png) | [完整配对按钮](assets/ios-minna/largest-secret-se.png) |

密钥输入阶段的截图有空白区域；键盘可见性以非密钥输入截图和 UI 控件坐标断言为依据，不用空白截图推断键盘行为。

## 变更文件与完成边界

实现集中于 `HealthBridge/UI/`、`AppModel.swift`、`SyncCoordinator.swift` 和 Xcode source membership；单元测试检查状态优先级、忙碌门禁和暂停队列，UI tests 覆盖用户可操作流程。完整文件与 SHA-256 见[本轮 manifest](ios_minna_manifest.json)。

本轮核心界面与合成验证范围已完成，未发现未修复的交互阻断；功能性自动化与截图复核共同作为证据。本轮不变更 P5/RW4 历史验收结论，不部署 Railway，不上传真实健康数据，不推进 Private Beta 发布门槛。真机系统授权、当前签名构建、设备锁定后的 Data Protection 仍按既有计划单独验收。
