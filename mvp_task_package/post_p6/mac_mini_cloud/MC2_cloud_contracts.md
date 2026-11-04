# MC2：云模式合同与决策

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：D1 覆盖本包；D2/D3 明确后才能定稿对应合同。可先准备不依赖 Provider 的合同草案。

## 目标与交付

将显式 cloud mode 作为独立 post-P6 变更记录，不覆盖 confirmed 历史。建议新增 `contracts/post_p6_cloud_mode.md`、`contracts/cloud_context_minimized_v1.schema.json` 及 task-package 镜像、正反 fixture 和合同测试。

## 执行步骤

1. 明确云模型实际用途与用户输出：当前 worker 报告是确定性模板；保留现有行为，不将其标成云推理。若 D2 选择模型撰写报告，先确定输出验证、持久化、审计和医疗边界再实现。
2. 记录唯一 Provider/Model/精确 HTTPS endpoint、无 fallback、显式开启/撤回、请求次数或费用上限、超时重试边界。Provider 未确定时不以任意 URL/model 占位放行。
3. 逐字段限定外发 context 的指标、时间窗口、粒度、条数/字节上限和去标识规则；拒绝未知字段、raw samples、设备标识、external_uuid、DB/Inbox 路径及未受控历史会话/工具返回。
4. 明确 cloud input 的唯一路径、最小化发生位置及 Gateway 上下文装配限制。只在 system prompt 中说“不要上传”不算阻断；用捕获的实际出站 fixture 证明未绕过最小化。
5. 明确 worker/Gateway 独立凭据、server 授权范围、model_profile/provenance 和 cloud 开启、调用、拒绝、撤回审计。对现有 schema 逐项评估；不能以改变 model_profile 字符串伪造推理来源。
6. 记录 Provider 的保留、训练使用、地域、子处理者和删除政策来源及日期，供用户确认；不预设任何供应商的隐私结论。
7. 写明 TLS proxy 只限制 CONNECT/SNI host:443，不解密且不验证 HTTPS path。精确 endpoint/path 由应用合同与测试控制。

## 验收

- [ ] D2/D3 对应内容无 TBD，真实数据范围 D5 可延后到 MC5，但未确认时只允许合成数据。
- [ ] 默认关闭、未同意、撤回、未知模型/endpoint、超限/未知字段、缺失审计均有发送前拒绝测试。
- [ ] 新旧模型及报告来源语义清楚，保留 P0–P6 既有安全行为；契约镜像一致。
- [ ] 如需 schema migration 或改变既有产品输出合同，列出具体方案等待裁决，不在部署实现中暗改。

本包交付合同与测试，不执行付费 Provider 调用、不发送真实健康数据。下一步：[MC3](MC3_gateway_and_egress.md)。
