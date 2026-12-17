---
evidence_id: IOS-DAILY-RECEIPT-2026-12-15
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
result: PARTIAL
limitations:
- 历史请求已到达中转，尚未证实手机已保存该历史包。
- 未核对屏幕显示的具体健康值，未进行持续 48 小时离线、真机锁屏、跨时区或 120 天回补压力测试。
---

# 本人分析真机接收核验

继[配对入口修复](healthbridge_daily_access_2026_12_15.md)后，原设备已重新配对。Mac 本地管理接口显示同一主成员的设备和每日授权均为 active，授权范围 60 天，发布状态 ready，无发布错误。

- Relay 的授权登记、摘要发布、当前和历史读取请求均有 HTTP 200。授权前两次读取返回 403，开通后当前包已成功下发。
- Mac 已发布当前与历史两个密文包。iPhone 的缓存状态为 ready，策略版本、设备、配对代次、授权及密文摘要与当前包相符。手机当前包及 Mac 发布副本的 SHA-256 一致。签发与到期时间相差 48 小时。
- [手机缓存实现](../../packages/relay-security/Sources/RelayPhone/PhoneDailyStore.swift)在验签、解密并核对成员和日期后才提交缓存。核验只检查了加密缓存的状态、版本、公开信封头及一致性，临时副本在本次检查内删除。未导出健康明文或访问手机私钥。
- 首次检查时，手机尚无历史缓存和对应的已接受版本记录。历史读取 HTTP 200 只证明服务端返回了响应，尚不能判断是切日取消、传输中断或其他原因。保留该项待复核。
