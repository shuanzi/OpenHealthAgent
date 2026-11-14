---
evidence_id: phone-results-lan-device-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: c04ff378f43d7081d472b83b08a2452c3f9deba4
worktree_state: clean
environment: Mac 原生 Keychain、iPhone XS Max、同局域网临时 HTTPS
data_class: synthetic
commands:
  - command: >-
      PYTHONPATH=services/health-server:scripts python3 scripts/phone_results_lan.py gate
      --directory <本轮证书目录> --host <本轮局域网主机名> --address <本轮局域网IPv4>
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server:scripts python3 scripts/phone_results_lan.py serve
      --directory <本轮证书目录> --host <本轮局域网主机名> --address <本轮局域网IPv4>
      --relay-config <本轮单手机配置>
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session <本轮实体会话目录>
    result: FAIL
    exit_code: 65
result: PARTIAL
limitations:
  - 业务 XCTest 在凭据提交前超时，真实上传、回执、结果显示以及错峰取件均未运行。
  - Safari 默认 HTTPS 探针验证系统信任和端点可达，业务请求由独立 App 流程验收。
  - Railway 实际双入口及业务异常与恢复未运行。
---

# 手机结果局域网真机续验

本轮通过了 Mac 原生 Keychain 预检、同一 relay 的局域网双入口门禁及实体 iPhone 的默认 HTTPS 探针。签名业务 App 实际完成 v2 公钥登记，等待提交凭据满 600 秒后终止。手机结果业务 2–4 项仍为 `NOT_RUN`，整包 `PARTIAL`。全程使用合成数据和一次性测试密钥，模型调用为零。[脱敏结果与证据散列](phone_results_lan_device.json) [本轮之前的局域网准备记录](phone_results_lan_preparation.md)

## 已验证的前置与安全门禁

- Mac 在 18:14:22（北京时间，下同）实际完成一次性结果签名钥匙创建、读公钥、签名并验签。原生 helper 的私钥读取拒绝和删除后 `-25300` 均已验证。之前 `-25308` 的失败证据保留。Mac 使用既有 `8ddf14e` 签名原生组件，核对相关源码输入与本轮一致。签名 iPhoneOS App 来自 `c04ff378`，运行读回 build ID `01034324-fba6-4363-8662-f06a1b1a838f`。
- 18:16:45，实体 Safari 读到本轮匿名 HTTP 标记，服务端记录同路径 HTTP `200`，Mac 端未访问该标记。随后主动停止探针，外层命令退出 143，进程和端口已释放。
- 真实局域网 `.local:18443` 通过 Mac 独立客户端信任上下文，严格校验证书链与主机名；回环 `8080` 使用同一应用与队列。三组独立控制对象验证合法结果 POST 和 GET、同字节重复提交不续期、签名、角色、重放和归属边界。撤销三组控制后再次拒绝访问，密文和临时队列清理，两个监听关闭。门禁退出 0。此前本机自连超时的具体原因尚未证实。
- 本轮临时 CA 只签发一张匹配 `.local` 的服务端证书。CA 私钥仅在生成进程内，服务端私钥留在本机受限文件。通过限时单次局域网 GET 交付只含一张公根证书的描述文件，服务日志记录 1854 字节和文件散列，发送后监听关闭。外层脚本写退出码时使用了 zsh 保留变量并退出 1，日志中实际的 `200` 与停止事件和设备安装证据均保留。
- 通过独立 Apple 原生 XCTest 设置助手读回设备证书详情。读取详情尝试退出码为 `65 → 0`，信任设置尝试为 `65 → 65 → 0`；未通过的尝试未进行目标操作。完整公钥、签名、序列号、主体、签发者和有效期与本轮公根匹配。设备详情未单列 SHA-256 指纹。Apple XCTest 实际完成唯一本轮公根的完全信任由关闭切为开启。Pinky 只做一次只读能力探测后释放，未操作设置。设置尝试属于证书前置。随后实体 Safari 以默认 HTTPS 打开同一 `.local` 主机，看到随机标记，无警告绕过。服务端 18:50:07 记录匹配的 HTTPS `200`，探针自停、退出 0，端口释放。

## 真机业务结果

固定签名 App 在实体 iPhone 上进入 `prepared`，Mac 核对公开登记并仅为本轮单手机配置 relay。该实例的回环 `8080` 和局域网 HTTPS `18443` 使用同一个应用和队列，两个 `/healthz` 均为 `200`。`serve` 的结论仅覆盖服务健康与收尾。XCTest 消费 `activate` 后进入 `awaiting_credential`，等待 `submit` 满 600 秒，于 19:05:03 记录 `aborted`，随后完成测试清理并退出 65。实际未观察到 `https_started`、HealthKit 读取、Outbox 采集或结果读取阶段。

19:05:51 只读检查本轮 relay 持久状态，鉴权 nonce、已接受 envelope、上传密文、A2、结果和审计行均为 0。服务未启用请求访问日志，该快照只覆盖实际留下的鉴权与业务状态。Mac owner、worker 均未启动。此前[本地 Swift CLI 的双批次与错峰读取](phone_results_online_preparation.md)结论保留。

## 清理与下一次执行

真机 XCTest 清理通过，隔离 App 数据为空，无本轮测试 runner。独立设备回读确认唯一临时描述文件由 1 项降到 0，该描述文件只含本轮公根；此前安装的签名 App 与 Runner 保留。未另行启动移除后的 TLS 探针。

局域网 relay 正常退出 0，撤销本轮配对和两项凭据并确认密文为 0。临时队列、双入口、辅助监听及运行记录均已释放；Mac 上的六项本轮 TLS 和描述文件已逐项删除并读回。Mac 协调器随未完成会话退出 1，清理通过，六项原生钥匙均读回 `-25300`，临时 SQLCipher、凭据配置、保护进程和 FIFO 均已移除。本轮 Mac 临时 worktree 检查干净且未被引用后正常移除，其他 worktree 未改动。

再次运行需要新的临时证书和一次性身份，并在真机凭据窗口内完成输入与提交。实际业务 HTTPS、显示对应关系和 Mac 停止后的首次取件仍待验收。业务异常与恢复、Mac 睡眠和 iPhone 首次解锁前测试后置。Railway 本轮没有配置或部署。[工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md) [当前状态](../STATUS.md)
