---
evidence_id: IOS-DAILY-FIELD-2026-12-15
work_packages: [IOS-DAILY]
checked_at: "2026-12-15"
code_baseline: ee33fc2868cfbee1f2ccf2a97030a82208c824bd
worktree_state: dirty
change_manifest: docs/evidence/healthbridge_daily_field_2026_12_15.json
environment: signed-iphone-existing-macos-owner-and-railway-relay
data_class: personal-local-redacted-metadata-only
commands:
- command: codesign --verify --strict --deep <signed-app>
  result: PASS
  exit_code: 0
- command: xcrun devicectl device install app --device <device> <signed-app>
  result: PASS
  exit_code: 0
- command: xcrun devicectl device info apps --device <device> --bundle-id <bundle>
  result: PASS
  exit_code: 0
- command: python -m pytest -q -c /dev/null --noconftest -p no:cacheprovider scripts/relay_queue_tests
  result: PASS
  exit_code: 0
  summary: 77 passed with the staged Relay source tree
- command: uv pip check --python <release-python>
  result: PASS
  exit_code: 0
  summary: 15 packages compatible
- command: "<release-python> (read-only backup projection into local Swift FieldCheck)"
  result: PASS
  exit_code: 0
  summary: 60 days, two visibility modes, signature, encryption, history reference, expiry
result: PARTIAL
limitations:
- 本人设备授权与首份真实摘要接收待现场核对。
- 未做持续 48 小时离线、真机锁屏、跨时区或 120 天回补压力验收。
---

# 每日健康现场验证

本次在既有家庭环境更新了已签名的 iPhone App、Mac 常驻服务、桌面 App 和 Relay。源码范围见[变更清单](healthbridge_daily_field_2026_12_15.json)，本地自动化结果见[前次记录](healthbridge_daily_local_2026_12_15.md)。

## 更新与回读

- iPhone 原位安装。校验开发签名、设备适用性与只读 HealthKit 权限。通过设备清单确认应用可执行包位置已变化，并与安装回执一致。未卸载旧 App。
- Relay 继续使用原服务和数据卷。第一次构建时，暂存目录的源码仅文件所有者可读，容器以普通用户启动报权限错误，切换期间健康探测超时。仅修正上传包中非敏感源码和目录的可读、可遍历权限，重新部署后平台状态为 SUCCESS。健康探测返回 200，未授权的当前摘要请求由 404 变为 401，Mac 原有管理鉴权与配对信箱验证通过。
- Mac 停写后备份加密仓库、启动配置和桌面程序。新版本在独立目录运行，保留原密钥提供方式和仓库。回读确认原仓库、主成员活动设备和当前配对代次一致，数据库可用，桌面签名及安装后二进制比对通过，常驻服务和桌面进程均已启动。

## 本人数据计算与手机端代码验证

在仓库所在 Mac 只读打开加密备份，按本人活动设备、四个基础组、简报关闭生成当前和历史摘要。今日准备度和健康趋势结构均存在，今天及此前 59 天的两个包均在协议上限内。一次计算约 1.35 秒。

在同一台 Mac 内使用一次性测试密钥封装结果，经内存管道交给 Swift 校验程序。它调用手机的 DailyEnvelope、DailyPayload 和 DailyProjection 实现，核对签名、解密、历史引用、当前包到期边界及 60 天逐日的普通和隐藏评分两种显示模式。未向线上 Relay 发送这批测试信封，未向设备写入测试授权。

## 尚待核对

待在 Mac 与手机当面核对授权短码，确认 Mac 发布成功、手机验签解密并分别打开今天与历史日期。当前现场结论为 PARTIAL。离线到期边界通过指定校验时间测试，未经过真实的 48 小时离线观察。未开启云模型、写入 Apple 健康、替换既有上行配对或导出个人健康内容。
