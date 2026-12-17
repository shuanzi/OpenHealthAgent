---
evidence_id: IOS-DAILY-HISTORY-2026-12-15
work_packages: [IOS-DAILY]
checked_at: "2026-12-15"
code_baseline: ee33fc2868cfbee1f2ccf2a97030a82208c824bd
worktree_state: dirty
change_manifest: docs/evidence/healthbridge_daily_receipt_2026_12_15.json
environment: existing-macos-owner-railway-relay-physical-iphone
data_class: personal-encrypted-delivery-redacted-metadata
commands:
- command: "<owner-python> (read active member device, POST /local/v2/daily/status, compare published envelope fingerprints)"
  result: PASS
  exit_code: 0
- command: "xcrun devicectl device copy from --device <device> --domain-type appDataContainer --domain-identifier <bundle> --source <encrypted-daily-cache> --destination <private-temporary-file>"
  result: PASS
  exit_code: 0
result: PASS
limitations:
- 本次只验收今日和历史摘要的真机接收，未逐项核对屏幕上的健康数值。
- 未进行持续 48 小时离线、真机锁屏、跨时区或 120 天回补压力测试。
---

# 历史分析真机接收复核

[首次核验](healthbridge_daily_receipt_2026_12_15.md)时，手机已接收今日包，历史包尚未保存。用户切换到昨天后，Relay 于北京时间 22:47:26 返回历史包，HTTP 状态为 200。随后在同一台 iPhone 回读，确认两个包均已写入受保护缓存，状态为 ready。

- 今日和历史包的 SHA-256 分别与 Mac 已发布的对应密文一致。历史包的版本和摘要也与今日包签名内的历史引用一致。
- [手机端](../../packages/relay-security/Sources/RelayPhone/PhoneDailyStore.swift)仅在验签、解密、日期和授权校验通过后提交历史包。当前授权回看范围为含今天在内的 60 天。历史展示受今日包的 48 小时有效期限制。
- 本次复核沿用首次核验的构建，更新验收记录前逐项核对原清单的 62 个文件，未发现变化。只核对状态及加密信封元数据，临时副本已删除，未读取健康明文或手机私钥。未改动应用、部署或授权。
