---
evidence_id: phone-results-lan-normal-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: ebf3aa1250e1391081bb4fb03c02902a71132961
worktree_state: clean
environment: 有线 iPhone XS Max、Mac 原生 Keychain 和 SQLCipher、局域网可信 HTTPS relay
data_class: synthetic
commands:
  - command: python3 scripts/rm5_iphone_core.py run --session <本轮实体局域网会话>
    result: PASS
    exit_code: 0
  - command: python3 scripts/phone_results_mac_session.py <本轮 Mac 协调器参数>
    result: PASS
    exit_code: 0
  - command: python3 scripts/phone_results_lan.py serve <本轮双入口及合成配置>
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 局域网正常结果业务通过，Railway 双入口未运行。
  - Mac 停止仅指本机 owner 和 worker，relay 仍可达。
  - 真机本轮结果未产生实际零值；异常与恢复专项继续后置。
---

# 手机结果局域网双批次真机验收

固定候选 `ebf3aa1` 的实体 iPhone 局域网正常业务通过。一次性上传凭据经有线 USB 密文导入，真机完成两次 HTTPS 上传、A1 留存、A2 释放及结果查看。第二份结果发布至 relay 后，iPhone 在 Mac owner 与 worker 停止时首次取回。完整 XCTest 退出 0，共 18 阶段，Mac 协调器退出 0。数据全部合成，模型调用为零。整包保持 `PARTIAL`，Railway 本轮未运行。[脱敏结果与证据散列](phone_results_lan_normal.json) [此前两次尝试记录](phone_results_lan_retry.md) [首次实际结果记录](phone_results_lan_first_result.md)

## 核心业务功能

| 验收项 | 结论与取证 |
| --- | --- |
| 1. 正常验收入口 | `PASS`。本机 Python 55 项及 72 个子用例通过，原生 UI 时间断言同时接受实际格式分隔并拒绝错误日期、时区或分钟。真实 App 与 Mac 协调入口均完整退出 0。公开哨兵及静态向量的验收见[USB 密文导入](phone_results_usb_credential.md)。 |
| 2. 实体 iPhone 结果获取 | `PASS`。同一真机会话的两个合成批次各有待上传时的真实 Outbox 读回和 A1 保留证据；relay 在各批入库前已实际持久同一密文。两个有效 A2 各自释放对应批次。手机以可信局域网 HTTPS 取回并在 App 内验签解密两份结果。 |
| 3. 真机显示与快照对应 | `PASS`。首份结果显示 2026-11-09 的 1234 步，睡眠暂无数据。第二份显示同一覆盖日的 1234 步及睡眠 1 小时。两份的日期、单位、Mac 完成时间、逐条入库/A2 锚、结果记录和密文散列均对应。真机先显示已入库等待，再显示可查看；第二批已入库时仍保留较早结果。实际零值保留本地与模拟器的[既有证据](phone_results_online_preparation.md)。 |
| 4. Mac 停止后首次取回 | `PASS`。手机刷新前只持有第 1 份且提示新批等待，Mac 发布第 2 份后停止 owner 和 worker，回环端口实际拒绝连接。relay 的 SQLite 只读取证确认第 2 份结果密文已经持久，随后放行真机首次获取第 2 份。与 Mac 停止见证和真机解密结果的 session、build、本机 A2 确认顺序、commit 和密文散列一致。 |
| 5. 结果路由双入口 | 局域网 `PASS`。既有实际局域网 `18443` 与回环 `8080` 的正向结果 POST/GET、三组作用域门禁取证保留；其 relay 与门禁源码相比最终候选无变化。本轮单手机业务实例两个入口同应用同队列、健康均 `200`，relay 独立读回两条 A2 与两份结果，原上传密文为 0。Railway 实际双入口 `NOT_RUN`。 |

关键时序（北京时间）：23:20:42 真机验第二 A2，仍持有第 1 份结果。23:21:01 relay 确认第二 A2 持久且未有第二份结果。23:21:17 Mac 报告第二份已发布、owner 和 worker 已退出。23:21:34 从 relay SQLite 验证持久结果与停止见证一致。23:21:52 真机显示本次刷新读到的第 2 份结果。检查未额外发结果读取 HTTP 请求；时点取自阶段观察，不能据此精确推算请求耗时。

## 安全门禁

iPhone 信任本轮安装的临时公根，App 保持默认 TLS 校验，通过正确 `.local` 主机名访问本轮业务实例。Mac 使用本机回环处理，两批均在原生 SQLCipher `4.20.0 community` 写入并有逐条入库及发布审计。两个任务各在 A2 后由独立签名 worker 完成，退出 0。该 worker 能读取自己的密钥，读取 owner 密钥、结果签名密钥、数据库、owner helper 及 Launch Services 通道均被拒绝。既有局域网三组控制门禁覆盖 HMAC、防重放、角色和跨配对隔离。[局域网门禁证据](phone_results_lan_device.md#已验证的前置与安全门禁)

实际业务有线导入时，App 的一次性 X25519 收件身份与同一签名 build、session 和登记绑定。真机报告该阶段通过。指定范围内 286 项文件扫描未匹配本轮实际一次性 HMAC 的原始值、编码或前缀。该扫描结论限于所检文件。真机驱动原单端报告的后端为 `NOT_RUN`、核心为 `PARTIAL`，本报告的局域网核心结论另有独立 Mac 与 relay 记录支持。

## 用户要求后置的异常与恢复

本轮只运行正常双批次。断网、崩溃、重复投递、回执丢失、租约、超限等异常与恢复，以及 Mac 睡眠和 iPhone 首次解锁前均未运行。之前的窗口结论按各自证据保留。

## 运维与清理

真机 Outbox、结果范围和有线密文交接文件读回为空，runner 为 0。唯一临时公根描述文件在设备的清单由 1 到 0，已有本地网络权限保持。未运行移除后的 TLS 负向复测。六项 Mac 原生钥匙逐项读回 `-25300`，本轮临时 SQLCipher 范围、HMAC/配置、FIFO 和 guard 已删除，owner 进程与端口均消失。Mac 临时运行 worktree 检查干净并正常移除。relay 正常退出 0，撤销本轮配对及两项凭据，清除密文及队列，两端口释放。包括私钥及描述文件在内的六项本机 TLS 资产均按本轮清单删除。Railway 未配置或部署，原 RW2 未操作。[当前状态](../STATUS.md)
