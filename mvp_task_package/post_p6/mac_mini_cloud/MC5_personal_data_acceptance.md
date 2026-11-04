# MC5：个人真实数据受控验收

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：MC4 通过、D4/D5 已确认、[WP1](../WP1_production_security_hardening.md) 验收通过，当前源码签名 iOS build 与 TLS 可用。

## 目标与交付

仅在用户确认的指标、时间范围和小样本内，验证 iPhone → 生产加密仓库 → 最小化云上下文 → 受控输出/审计。交付脱敏实机报告、同意/撤回和删除验证；最高评估为受控个人使用的 Internal Alpha。

## 执行步骤

1. 复验 WP1 的 SQLCipher、密钥生命周期、错误/缺失密钥拒绝以及 disconnect、iOS bridge 删除、Mac warehouse 删除三类合同。不得回退 dev/plaintext。
2. 锁定 source commit、工具链、版本/build、签名 artifact 与已安装真实设备的对应关系。历史安装 App、模拟器和 mock 不替代 current signed build。
3. iPhone 使用 D4 已确认的可信 HTTPS 入口，验证只读权限、HMAC ingest、真实断网 Outbox、恢复重试、去重、OpenClaw 离线积压与恢复。
4. 明确展示实际将外发的聚合字段、范围和 Provider，取得 D5 范围内的显式开启；禁用/撤回、超范围、审计失败均在发送前拒绝。
5. 在受控环境核验真实出站内容符合合同；不将原始请求、健康值或用户 prompt 上传工单或加入证据包。云端解释与既有确定性报告分别标注来源。
6. 验证删除影响与不可恢复限制，不声称本地删除可抹除 Provider 已接收的数据；只按已明确授权的目标和范围执行删除验证。

## 验收

- [ ] current signed build、可信传输、SQLCipher production 和数据范围同意均有对应证据。
- [ ] 真机断网/恢复、去重、worker recovery、最小 cloud context、审计和来源验证通过。
- [ ] 撤回阻断后续外发，三类删除合同验证完成，健康数值与凭据未进入日志/报告。
- [ ] 未实施 TestFlight、邀请、App Review 提交或公开发布；Private Beta/public release 仍按独立 gate 判断。

原 [WP2](../WP2_private_beta_release_candidate_gate.md) 的无 cloud-mode 条件不能直接证明本路线 Beta ready。若用户后续希望进入云版本 Beta，先准备 RC gate 补充决策，保留已有门槛和实际未完成项。
