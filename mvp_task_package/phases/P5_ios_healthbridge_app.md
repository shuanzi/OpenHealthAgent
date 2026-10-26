# P5. iOS HealthBridge App

## 目标

实现轻量 iOS 采集器：HealthKit 授权、只读采集、本地 Outbox、与 Mac / 本地主机配对、上传同步和状态面板。

## 可改范围

允许修改：

```text
SwiftUI 页面布局
Outbox 存储实现
批量上传大小
后台同步触发策略
配对 UI 细节
```

不得修改：

```text
第一版只读 HealthKit
分组授权
核心数据范围
敏感数据暂缓
不写 HealthKit
不上传云端
不直接和第三方服务通信
```

## 任务

1. 实现 onboarding：价值说明、分组授权、同步状态。
2. 实现 HealthKit authorization manager。
3. 实现 MVP 指标的 HealthKit reader：activity、workout、sleep、heart trend、body metrics。
4. 实现 anchored / incremental sync 抽象；真实后台能力可渐进，但必须支持打开 App 和手动同步。
5. 实现本地 Outbox：pending、sent、failed、retry。
6. 实现配对 Mac / server URL / device id / secret 保存。
7. 实现 HMAC 上传到 `POST /api/v1/mobile/ingest-batch`。
8. 实现 sync status 页面：上次同步、待上传数量、server 状态、授权状态、错误信息。
9. 实现手动重新同步和暂停同步。

## 验收条件

```text
用户可按组授权核心 HealthKit 数据
App 不请求暂缓敏感数据的默认权限
App 不写 HealthKit
断网时数据进入 Outbox
网络恢复或手动同步可上传
重复上传不会造成 server 重复入库
同步状态可解释失败原因
```

## 测试方式

```text
unit: HealthKit type mapping / payload mapping
unit: Outbox state machine
integration: mock health-server upload
UI smoke: onboarding / sync status
static check: no HealthKit write authorization / no cloud SDK / no third-party upload
manual test: real device small data sync
```

## 阶段完成输出

```text
iOS HealthBridge App skeleton
HealthKit reader
Outbox uploader
同步状态 UI
P5 acceptance checklist
```
