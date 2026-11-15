---
evidence_id: phone-results-railway-preparation-2026-11-15
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-15"
code_baseline: 689b91c24c49b18f0536d0335b45b9f1a7fbd6fa
worktree_state: dirty
change_manifest: docs/evidence/phone_results_railway_preparation.json
environment: 本地 Docker linux/amd64 双入口、Darwin SQLCipher 4.20.0、iOS 26.4 模拟器
data_class: synthetic
commands:
  - command: docker build --platform linux/amd64 -f deployment/railway/relay/Dockerfile -t oha-results-remote-prep:runtime .
    result: PASS
    exit_code: 0
  - command: docker build --platform linux/amd64 -f deployment/railway/rm5-probe/Dockerfile -t oha-results-remote-prep:probe .
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server:scripts python3 "$RM5_REHEARSAL_DIR/rehearse.py"
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server:scripts python3 -m pytest -q --tb=short
      scripts/test_phone_results_remote_probe.py scripts/mac_processor_tests/test_results.py
      scripts/test_rm5_boundary_probe.py scripts/test_rm5_tools.py scripts/test_rm5_iphone_core.py
      scripts/test_rm5_iphone_build.py scripts/test_rm5_iphone_credential_seal.py
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -configuration Debug -destination "platform=iOS Simulator,id=$RM5_SIMULATOR"
      -only-testing:HealthBridgeTests/AppModelTests/testRM5USBImportsPythonVectorOnlyOnceAndRejectsChangedBinding
      -only-testing:HealthBridgeUITests/HealthBridgeUITests/testRM5RailwayUSBMatchesOnlyTheApprovedGeneratedOrigin
    result: PASS
    exit_code: 0
  - command: swift test --package-path packages/relay-security --filter 'PhoneRelayHTTPTests|PhoneOutboxTests/testResults'
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild build -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -configuration Release -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 容器 HTTPS 为本地受限网络和临时信任链，Railway 真实双入口、设备签名预检和实体 iPhone 在线取回由后续独立窗口记录。
  - 容器只验结果双入口和配置切换，Mac 专项是原生 SQLCipher 测试。USB 准入和密文导入使用 Python 测试及实体前的模拟器验证。
  - 异常与恢复继续后置。平台实际用量、构建隔离与资源删除本轮尚无验收结果。
---

# Railway 结果回程本地准备验收

本轮补齐原有真机结果路径与 Railway 的差异。合成数据、一次性测试密钥及模型调用 0。与此前实体 iPhone 局域网和 RM5 远端 C01–C06 相应的版本、范围和结论见原记录。联合测试使用原生 Python 3.12 及项目锁定依赖。命令中的 `RM5_REHEARSAL_DIR`、模拟器 XCTest、Release 和 Swift 原日志位置与散列记录在脱敏索引。[执行步骤](../deployment/relay_phone_results_remote_plan.md) · [脱敏结果与代码变更散列](phone_results_railway_preparation.json)

- **探针和持久卷。** 使用默认 runtime 镜像执行受控一次性新卷初始化，再以 UID/GID 10001 启动业务进程，私网阶段通过 42 项检查。只读队列身份为结果 schema v2，前两条控制信封已有结果，第三条已有 A2 且无结果。随后启动本地可信 HTTPS 转发到同一监听器。公网阶段 28 项通过，首次发布第三份结果。双侧交叉 GET 和队列散列、原期限一致，relay 实例及卷未变。两个阶段分别完成 HMAC、即时 nonce、时间窗、越权及方法/路径门禁。运行镜像实查未包含探针、验证文件、fixture 或 pytest。
- **撤销及配置切换。** 三个预检配对和四项 HMAC 持久撤销。两侧请求被拒，队列中三份控制结果密文均已删除，原 A2 和槽位元数据保留。使用同一仓库和逻辑卷换入一台新合成手机及新 consumer，读回实际非 root PID 1、配置和本机公开登记散列吻合。旧控制请求仍被拒，新 consumer 无控制任务可领，新 upload 能正常取得 A1。演练覆盖配置切换的目的和隔离边界，恢复矩阵继续后置。
- **Mac 与 USB。** Mac 协调入口接受预分配的规范仓库和逻辑卷 UUID。联合 Python 回归 108 项及 87 子项通过，覆盖源、阶段限制和 SQLCipher 结果用例。USB Railway 模式核对精确 origin、签名构建、规范 offer、本机唯一合成登记及同一凭据，保留有线和一次性 HPKE。iOS 26.4 模拟器的两项针对性测试和 Swift 协议 7 项通过，Release 构建未含 USB 验收标记。实体 iPhone 的在线有线导入需随本轮实际验收取证。
- **运维。** 本地演练使用独立容器、内部网络、一次性卷和临时证书，均按目录与 Docker 标签清理。Railway 资源与现有 RW2 未操作。
