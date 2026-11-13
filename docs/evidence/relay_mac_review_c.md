---
evidence_id: relay-mac-review-c-2026-11-13
work_packages: [RM-REVIEW-C, RM4, RM5]
checked_at: '2026-11-13T18:13:40+08:00'
code_baseline: 3dd80a3bd9dacbb54675752aa4d5d1c140be6c5a
worktree_state: clean
environment: macOS 27.2 arm64，CPython 3.12.13，Xcode 27.2／27B52，iPhoneSimulator SDK 27.2／24B8118，iPhone 17 Pro 模拟器 iOS 26.4
data_class: 合成数据、一次性测试密钥、零模型调用、零 Railway 操作
commands:
  - command: >-
      PYTHONPATH=services/health-server:scripts python -B -m pytest -q -c /dev/null --noconftest -p no:cacheprovider
      scripts/test_rm5_boundary_probe.py scripts/test_rm5_tools.py
      scripts/relay_queue_tests/test_api.py::test_authenticated_invalid_envelope_is_not_enqueued
      scripts/test_rm5_iphone_build.py scripts/test_rm5_iphone_core.py
    result: PASS
    exit_code: 0
  - command: >-
      swift test --package-path packages/relay-security --scratch-path "$RM5_SWIFT_SCRATCH"
      --filter PhoneOutboxTests/testCorrectlySignedWrongEpochReceiptDoesNotReleaseBatch
    result: PASS
    exit_code: 0
  - command: >-
      python3 scripts/rm5_iphone_core.py build --reviewed-sha "$RM5_REVIEWED_SHA"
      --simulator "$RM5_SIMULATOR" --output "$RM5_BUILD"
    result: PASS
    exit_code: 0
  - command: >-
      python3 scripts/rm5_iphone_core.py configure --mode prepare --reviewed-sha "$RM5_REVIEWED_SHA"
      --build "$RM5_BUILD" --device "$RM5_SIMULATOR" --output "$RM5_SESSION"
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session "$RM5_SESSION"
    result: PASS
    exit_code: 0
  - command: >-
      python3 scripts/rm5_iphone_core.py fetch --session "$RM5_SESSION" --output "$RM5_SESSION/status.json"
      && python3 scripts/rm5_iphone_core.py report --session "$RM5_SESSION" --status "$RM5_SESSION/status.json"
    result: PASS
    exit_code: 0
  - command: XcodeBuildMCP build_sim，Release，CODE_SIGNING_ALLOWED=NO；只读核对 plist、可执行文件和现有 dylib
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - G03 在真实 loopback HTTP 与临时 SQLite 上取证，未执行 Railway 私网或公网。G04 Python 拒绝用例为 ASGI，Swift 用例使用合成回执和内存 key。
  - XCTest 只执行模拟器离线准备。未连接实体 iPhone 或调用 Mac 原生 Keychain。未执行手机 HTTPS、待上传真机取证或 Mac 逐条审计关联。
  - 构建清单在本机信任边界内关联源码、签名产物及运行 App，未提供独立硬件证明。sealed 构建隔离、镜像层及平台清理边界仍单列待验。
  - D01–D10 与首次解锁前继续后置。RM3、RM4、RM5 整包继续 PARTIAL。
---

# 修复包 C 聚焦验收

[审查处置计划](../relay_mac_review_plan.md)中的包 C 已完成本地定向验证。以干净候选 `3dd80a3` 构建并运行一次模拟器离线预演。独立审查指出的三项证据缺口均补充定向回归，包括服务端误绑与目标消失、以及误用旧审核 SHA。

聚焦 Python 执行 58 项及 32 个子用例，均通过。XCTest 离线准备执行 1 项，零失败、零跳过。错代次 Swift 用例执行 1 项，Release 编译和标记排除检查通过。后两项以 `c5dacaf` 运行，相关 Swift 与项目源码在后续审核 SHA 修复中未变。文档检查覆盖 161 份 Markdown、972 个本地链接、18 对镜像及 24 个工作包，检查器的 33 项测试和 P0／P6 文档门禁通过。

| 项目 | 观察结果 |
| --- | --- |
| 三组归属 | 在真实本地 HTTP 中，各自提交和读回匹配的控制信封。对同一持久目标，原归属 `200`，不同设备同代与同设备异代固定 `404`，原归属再次 `200`。服务端误绑、目标不存在或期间到期均阻止通过。 |
| G04 | 合法 HMAC 下的坏设备签名及非法信封返回固定 `401`，队列表保持为空。用同一已固定回执 key 对错误代次重签，手机批次保留，正确 A2 随后才释放。 |
| 本地构建身份 | 完整审核 SHA 与干净 HEAD 一致。配置和启动前验证签名、App 可执行文件及 Debug dylib、runner、测试包和 `.xctestrun`。不匹配的 SHA、变更后的产物或配置均在设备接触前拒绝。 |
| 实际运行身份 | XCTest 先从合成 App 回读公开构建 ID 和 session，进入 `build_observed` 后才准备配对。运行 ID 与清单一致，退出码 `0`，离线准备和清理均通过，`phone_https=NOT_RUN`。 |
| Release | 只读检查 plist、主可执行文件及现有 dylib，确认不含 `RM5AcceptanceBuildID`、`RM5_BUILD_OBSERVATION`、`RM5_QUEUE_OBSERVATION` 和 `RM5QueueObservation`。 |

本地可公开构建摘要如下。原始日志、签名资料和会话文件留在本机私有目录。

| 证据 | 摘要 |
| --- | --- |
| 构建 ID | `f6513ed7-b211-44c9-98fe-2b0deb9ee9df` |
| 输入清单 SHA-256 | `ea5a7c07ef40e75653e1b6d7a02cdb2ade1de946d4ab79021dc770f87108a6f8` |
| 构建清单 SHA-256 | `a255ab7c606de7be10b750e09cd994ac8bbef869624c0dc6a3924346631de32e` |
| 重写测试配置 SHA-256 | `70e0bd9347ff119f99e456835f942c297328ecc08e091a887cc4a789d038a4af` |

远端恢复前须确认新的窗口，冻结实际运行源码 SHA，刷新平台配额、签名、设备与 Mac 原生 Keychain。按[三组归属门禁](../deployment/relay_remote_synthetic_plan.md#g03-三组归属取证)先完成私网，再开放 HTTPS。核对同实例、配置和信封摘要后，撤销并回读全部探针配对及凭据。之后使用[原生入口](../deployment/relay_iphone_native.md)补可归因真机的非零待上传状态、同批次逐条审计与 XCTest 正常退出。历史验收与原始失败结果保留。

## 自动审查续报

[PR #40 的自动审查](https://github.com/shuanzi/OpenHealthAgent/pull/40#discussion_r4562129269)指出原有手机待上传到 Mac 提交审计的关联测试使用普通权限的 session 文件，也缺少本轮构建 ID。单独运行该测试复现了文件权限拒绝，退出码 `1`。测试夹具改用正式入口的私有 JSON 写入方法，并提供与 runner 回读一致的构建 ID，保留实际门禁和原关联断言。

修订后运行 `PYTHONPATH=services/health-server:scripts python -B -m pytest -q -c /dev/null --noconftest -p no:cacheprovider scripts/mac_processor_tests/test_evidence.py`，9 项通过，退出码 `0`。此修订仅改测试夹具及本续报，既有构建、Swift 与模拟器证据对应的运行源码没有变化。
