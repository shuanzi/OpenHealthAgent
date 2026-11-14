---
evidence_id: phone-results-lan-preparation-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: c04ff378f43d7081d472b83b08a2452c3f9deba4
worktree_state: clean
environment: Mac 本地、iPhoneOS 签名构建、局域网匿名探针
data_class: synthetic
commands:
  - command: python3 -m unittest discover -s scripts -p 'test_rm5_iphone_*.py'
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server python3 -m pytest -q -c /dev/null --noconftest
      scripts/mac_processor_tests/test_results.py -k 'offer_bytes or local_mac_transport'
    result: PASS
    exit_code: 0
  - command: >-
      python3 scripts/rm5_iphone_core.py build --reviewed-sha c04ff378f43d7081d472b83b08a2452c3f9deba4
      --signing-xcconfig <本机签名配置> --output <本机构建目录>
    result: PASS
    exit_code: 0
  - command: python3 -m py_compile scripts/phone_results_lan.py
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 签名构建未接触设备，连通探针结束前未收到手机端回读。
  - Mac 原生预检失败，未创建正式验收范围或启动业务 relay。
  - 实体结果 HTTPS、局域网双入口业务门禁及 Railway 缺少本轮有效运行证据。
---

# 手机结果局域网验收准备

用户已选择局域网和本轮临时证书。候选 `c04ff378` 增加了局域网验收工具、明确的 iPhone origin 选项和 Mac 回环接入选项。独立审查通过，同一 relay 应用和队列的监听设计为指定局域网 IPv4 的 HTTPS `18443` 与回环 `8080`。本轮使用合成数据和一次性测试密钥，模型调用为零。[执行说明](../deployment/relay_iphone_native.md#局域网临时-https-验收) [脱敏证据与散列](phone_results_lan_preparation.json)

| 项目 | 本轮结果 |
| --- | --- |
| 验收入口 | iPhone host CLI 34 项、Mac 协调器专项 7 项及 LAN 脚本语法检查通过。覆盖明确允许的 `.local:18443`、精确 origin 匹配、Mac owner 固定回环选项以及 canonical offer 兼容。 |
| iPhoneOS 签名 | 构建 `01034324-fba6-4363-8662-f06a1b1a838f`，核对 3 个签名产物、78 项源码输入、两个有效 profile、App 与 runner entitlement 及 Debug 取证点。两个 profile 均覆盖既有验收设备，构建未连接或操作实体 iPhone。 |
| Mac 原生 Keychain | 17:43:11（北京时间）单一一次性结果签名用途预检返回 `-25308`。同期系统日志记录 Keychain 锁定。该条目清理后读回 `-25300`，尚未创建正式验收密钥或业务会话。当前等待本机解锁后再核对。 |
| 局域网连通与门禁 | 匿名探针运行五分钟，于 17:42:05（北京时间）结束，端口已释放。窗口内没有手机 Safari 回读，手机连通性仍待验证。Mac 自连局域网入口超时，未生成有效门禁报告。局域网双入口门禁保持 `NOT_RUN`，此前[本机回环 HTTPS 与 8080 门禁](phone_results_online_preparation.md)的 PASS 保留。 |
| 真机 HTTPS 与远端 | 第 2–4 项真实 iPhone 取件、与 Mac 结果核对、Mac 停止后首次取件均为 `NOT_RUN`。Railway 双入口及部署未执行。 |

准备结束后，初次诊断证书文件已清理，仅保留本机脱敏取证。正式验收证书尚未生成或安装，检查时无本轮监听与业务 relay。未创建 Railway 资源。异常与恢复、Mac 睡眠及 iPhone 首次解锁前验证继续后置。整包保持 `PARTIAL`。[工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md) [当前状态](../STATUS.md)
