# MC3：独立 Gateway 与受限出口

> Mac mini 历史路线快照。正文状态不代表并行 worktree 当前结果；来源核对见 [D0 记录](../../../docs/evidence/d0_inventory.md)，当前路线与停点见 [STATUS](../../../docs/STATUS.md)。

状态：`NOT_STARTED / PLAN_PENDING_CONFIRMATION`。依赖：MC1 通过、MC2 对本包所需合同定稿，D1 覆盖本包。

## 目标与交付

在 `deployment/mac-mini/` 补齐独立 `openclaw-health-gateway` 和不解密 TLS 的 `cloud-egress-proxy`，实现 MC2 明确的 cloud-mode 边界及隔离测试；本包使用假 Provider 和合成 fixture。

## 执行步骤

1. 采用经 MC0 验证并 pin 的 OpenClaw lineage/version，建立专用 profile、agent、skill、workspace 和 secret。管理端仅绑定 loopback 的独立端口，保持既有 OpenClaw 原样。
2. 落实四层网络：core（ingress/server/worker）、gateway_link（server/Gateway）、proxy_link（Gateway/proxy）、egress（仅 proxy）。前三级 internal，Gateway 不接入 unrestricted egress。
3. Provider key 只进入专用 Gateway；worker/device/server/Gateway 的凭据按角色分开。优先使用 secret 文件；若 Provider runtime 必须进程内 env，按原方案在专用 entrypoint 读取后 exec，不写进 Compose，明确管理员信任边界。
4. 实现 MC2 的最小 context 装配、精确 endpoint/model allowlist、同意开关、审计和输出校验；本地模式保持兼容，云开关关闭时不会要求 Ollama 在目标机运行。
5. 跑假 Provider 的真实 TLS/proxy 流程，验证已批准 host:443 通行以及 direct egress、第二域名/IP、非 443、重定向、DNS 漂移、历史上下文污染和 secret 缺失时拒绝。
6. 验证 Gateway → server 的授权访问与 server → Gateway 未认证访问拒绝；不新增反向业务回调或把 token 由 server 注入 Gateway。

## 验收

- [ ] 容器网络成员、端口和非 root 等配置符合原方案；proxy 不解密 TLS，不接触明文 context/key。
- [ ] 直接绕过 proxy、误挂既有 OpenClaw network、未批准 endpoint/model/fallback 被部署或应用检查拒绝。
- [ ] 假 Provider 捕获的出站内容只包含合同允许的合成数据，所有隐私和审计失败按合同阻断。
- [ ] 未启用真实 Provider，未消耗云调用费用；未将确定性报告误记为模型推理。
- [ ] server、package、runtime、P6 回归通过，测试限制如实记录。

未来统一入口建议为 `make mac-mini-cloud-check`，当前尚不存在。下一步：[MC4](MC4_target_synthetic_acceptance.md)。
