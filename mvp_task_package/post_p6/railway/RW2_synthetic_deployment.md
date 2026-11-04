# RW2：Railway 合成部署验收

执行状态见 [STATUS](../../../docs/STATUS.md)。当前先完成 D0–D2 文档整理并汇报，等待用户确认后才恢复 Railway 实施；包级依赖与验收如下。

执行依据：[运行与发布设计](../../../docs/railway_technical_design.md)和[远端实施步骤及验收矩阵](../../../docs/railway_implementation_plan.md)。deployment active、健康检查和业务 E2E 分别核实。

## 目标与交付

部署独立 synthetic 环境，验证不依赖常开 Mac 的后端链路。建议交付 `docs/deployment/railway_synthetic_acceptance.md`、可复用的远端测试驱动与未来入口 `make railway-synthetic-check`。

## 执行顺序

1. 刷新账号和项目状态，按确认内容创建独立项目/环境，不复用未知资源。先配置预算与告警；workspace 级限额影响发生变化时明确报告。
2. 选择已通过 RW1 的固定源码 commit 或不可变镜像，配置 3 服务及仅 server 挂载的 Volume。只有 ingress 生成 HTTPS 域名；server/worker 不创建公网域名或 TCP proxy。
3. 配置专用随机测试凭据、显式 test/plaintext、PORT、resource/restart policy；关闭自动部署、休眠、可选 tracing/instrumentation、CDN 缓存和自动备份。应用与平台实际设置分别核实。
4. 验证启动顺序和 Volume UID/权限，server 初始化完成才 ready。从真实公网入口执行签名合成 ingest/sync-status；读取持久化状态与 reports/ack/audit 时使用受控私网测试进程或平台管理通道，不临时公开管理路由。
5. 运行正向与负向矩阵，包括代理路径签名、缺失/错误/过期凭据、重放、重复 batch、超限请求、未知路由、admin/OpenClaw 外部访问拒绝以及 worker token 的错误使用。
6. 在独立 synthetic 环境演练停止/恢复 worker、server 重启、重部署、短时依赖失联，确认 Volume 中数据保留、Outbox 收敛、报告幂等。演练不删除 Volume，不动其他项目或 Mac mini。
7. 演练 schema 兼容的版本回滚，验证应用响应与业务状态，而非只看 active；不能以平台代码回滚宣称数据恢复。
8. 用带标记的合成 fixture 检查应用和可访问平台日志，确认无 payload/secret 泄漏；结合拓扑、配置和运行证据记录模型调用为 0，未覆盖的出站观测限制如实说明。
9. 记录资源实际用量、预计持续成本、部署来源与测试结果；给出保留/停止方案。成功后停止推进并向用户汇报，首轮环境不自动删除。

## 验收

- [ ] HTTPS/HMAC → 聚合 → 确定性报告 → ack/audit 真实远端链路通过；没有依赖开发机上的常驻 worker。
- [ ] server/worker 无公开入口；ingress 精确路由、认证和超限/重放测试通过。
- [ ] 重启/重部署后持久化正确，离线积压恢复、重复处理和兼容版本回滚均有证据。
- [ ] 只有可追溯合成数据；无真实 HealthKit 配对、无个人数据库迁入。
- [ ] 没有 Gateway/模型 runtime/Provider key，模型调用为 0；确定性模板未被标成云推理。
- [ ] 账单范围、运行成本和后续停止方式已说明；不存在“健康检查通过即持续健康”的结论。
- [ ] 交付注明 Internal Alpha 合成环境；RW3–RW6、真实数据、模型调用和 Beta 发布均未获自动授权。

**本包结束即为首轮停点。等待用户确认后再进入任何后续包。**
