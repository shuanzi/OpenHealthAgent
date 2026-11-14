---
evidence_id: phone-results-native-local-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14T15:02:41+08:00"
code_baseline: ea167db88ced230c50ad40f4290cd997c55bcc1a
worktree_state: clean
environment: macOS 原生 Keychain／SQLCipher、Swift 协议客户端、签名 iPhone 离线 XCTest
data_class: synthetic
commands:
  - command: >-
      PYTHONPATH=services/health-server python scripts/phone_results_native_check.py
      --native-build <签名产物> --phone-binary <Swift 客户端>
      --report <本机报告> --data-parent <独立本机目录>
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session <模拟器 v2 离线会话>
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session <实体 v2 离线会话>
    result: FAIL
    exit_code: 65
result: PARTIAL
limitations:
  - Swift 协议客户端测试使用内存手机密钥。
  - 实体离线准备不激活，不发送业务请求，不能证明实体 HTTPS 结果回程。
  - 本轮没有创建或部署 Railway。异常与恢复、首次解锁前及睡眠继续后置。
---

# 手机处理结果原生续验

本轮以固定候选 `ea167db88ced230c50ad40f4290cd997c55bcc1a` 取证。仅使用合成数据、一次性测试密钥，模型调用为零。首次原生预检的 `-25308` 保存在[初次本地记录](phone_results_local.md)。后续结果单独报告。本文是取证文档，运行对应的源码始终是上述候选。

## 核心业务功能

**本地正常结果闭环通过。** 两个合成批次均在 A1 后保留，在独立 worker 启动前由有效 A2 释放。更新批次等待结果时，Swift 客户端仍可读上一份已验证快照。Mac 原生 SQLCipher 4.20.0 的只读查询逐批核实完成时间、入库及发布审计、A2 对应关系和实际已保存的密文字节。独立 worker 两次完成后，Swift 客户端分别验签解密并核对：

| 批次 | 手机协议客户端收件 |
| --- | --- |
| 1 | 2026-11-08 为 1234 步与 1.00 小时 |
| 2 | 2026-11-10 为 0 步、睡眠无数据；2026-11-12 为步数无数据与 0.00 小时 |

传输为本机回环 HTTP，Swift 客户端使用内存手机密钥。以此证明正常协议和 Mac 原生处理，实体手机结果显示有独立验收要求。

签名模拟器 v2 离线准备退出 0，核对实际构建、配对指纹、公开登记和清理。实体 iPhone 已完成签名构建、设备与空合成 scope 预检。首次运行在启用 UI Automation 时超时，XCTest 退出 65，未进入测试方法。实体 v2 公钥登记、Keychain 生命周期和实际 HTTPS 结果查看均为 NOT_RUN。

[脱敏结果摘要](phone_results_native_local_results.json)和[候选文件散列](phone_results_native_local_manifest.json)关联已核实的测试输出；原始设备标识、签名配置及日志留在本机受限目录。

## 安全门禁

真实 Mac Data Protection Keychain 存取通过，钥匙桥的 load 接口拒绝返回结果签名私钥。签名沙箱验证 worker 只能使用其自身密钥，读取 owner 密钥、结果签名钥匙条目和数据库，以及通过直调钥匙桥或 Launch Services 启动 owner，均被沙箱验证拒绝。未供密钥的 SQLite 无法读取 SQLCipher，合成 scope 文件哨兵检查通过，手机客户端加密缓存与 A2 锚点符合对应关系。之前的本机 HTTPS／8080 鉴权和跨归属门禁见[本地记录](phone_results_local.md#安全门禁)。

## 后置异常与恢复

D01–D10、Mac 实际睡眠和 iPhone 首次解锁前按用户要求后置。既有历史结果原样保留。

## 运维与清理

Mac 后验确认六项随机 Keychain 条目不存在，本轮临时目录、清理 journal 和确切进程均已回收。实体 iPhone 首次尝试后独立 App 合成 scope 递归为空，未激活联网或触发 HealthKit；模拟器离线准备的清理通过。原始日志、截图或设备标识保持本机受限。

结果查看的真实 iPhone HTTPS、Railway 私网及公网结果路由仍待另轮授权和运行，RM-PHONE-RESULTS 与 RM3/RM4/RM5 的整包不因此记为 PASS。
