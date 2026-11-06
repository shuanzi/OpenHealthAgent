# RW2：Railway 合成部署验收

执行状态见 [STATUS](../../../docs/STATUS.md)。首轮使用合成数据和确定性 worker，D3 暂缓。包级依赖与验收如下。

执行依据：[运行与发布设计](../../../docs/railway_technical_design.md)和[远端实施步骤及验收矩阵](../../../docs/railway_implementation_plan.md)。deployment active、健康检查和业务 E2E 分别核实。

## 目标与交付

部署独立 synthetic 环境，验证不依赖常开 Mac 的后端链路。建议交付 `docs/deployment/railway_synthetic_acceptance.md`、可复用的远端测试驱动与未来入口 `make railway-synthetic-check`。

## 执行顺序

1. 刷新账号和项目状态，按确认内容创建独立项目/环境，不复用未知资源。先配置预算与告警；workspace 级限额影响发生变化时明确报告。
2. 选择已通过 RW1 的固定源码 commit 或不可变镜像，配置双入口 server、独立 worker 及仅 server 挂载的 Volume。server 公网域名显式映射 8080；内部 8787 不配置 public domain/TCP proxy，worker 不开放入站。readback 检查所有附加域名与代理。
   - 回读 `synthetic` 环境下 health-server 的 Edge Rules 配置，核对 RW0 留下的套餐或配额问题，首轮应有 **0 条启用的自定义规则**。若平台未提供编辑器，须有可核验的平台依据证明该服务无生效规则。若只能确认“看不到配置”，记录 T22 证据缺口。
3. 配置专用随机测试凭据、显式 test/plaintext、公共/内部端口、公共 /healthz 平台探针、resource/restart policy；关闭自动部署、休眠、可选 tracing/instrumentation、CDN 缓存和自动备份。应用与平台实际设置分别核实。
4. 验证启动顺序和 Volume UID/权限，server 初始化一次且双监听均启动才 ready。从真实公网入口执行签名合成 ingest/sync-status；读取持久化状态与 reports/ack/audit 时使用受控私网测试进程或平台管理通道，不临时公开管理路由。
5. 从公网 HTTPS 和同环境私网直连 8080 两条路径，分别验证合成 ingest、sync-status、错误签名和同进程重放。核对拒绝请求无新增事实写入，继续执行重复 batch、超限请求、未知路由及 worker token 越权测试。实际部署探针与公网匿名 `GET /healthz` 各留一份证据。
6. 在独立 synthetic 环境演练停止/恢复 worker、server 重启、重部署、短时依赖失联，确认 Volume 中数据保留、Outbox 收敛、报告幂等。演练不删除 Volume，不动其他项目或 Mac mini。
7. 演练 schema 兼容的版本回滚，验证应用响应与业务状态，而非只看 active；不能以平台代码回滚宣称数据恢复。
8. 用带标记的合成 fixture 检查应用和可访问平台日志，确认无 payload/secret 泄漏；结合拓扑、配置和运行证据记录模型调用为 0，未覆盖的出站观测限制如实说明。
9. 记录资源实际用量、预计持续成本、部署来源与测试结果；给出保留/停止方案。成功后停止推进并向用户汇报，首轮环境不自动删除。

## 验收

- [ ] HTTPS/HMAC → 聚合 → 确定性报告 → ack/audit 真实远端链路通过；没有依赖开发机上的常驻 worker。
- [ ] 只有 server 公共入口对外；内部 8787 与 worker 无公网映射。T04 两入口交叉鉴权、T09/T25 入站控制、T22 全部域名/端口 readback 通过。
  - T25 请求头按[运行合同](../../../contracts/post_p6_railway_synthetic.md#http-和鉴权)分段验收，另附业务响应超时后在途名额保留、工作完成后释放的证据。
- [ ] 首轮 T22 回读证实 0 条启用规则，T05/T06 分别记录公网和私网直连 8080 的 HMAC 结果。仅在后续确认启用规则时，追加逐域名命中与放行、部署探针、移动签名与私网直连、停用规则后复测四项验收。[条件与通过标准](../../../docs/railway_implementation_plan.md#45-启用-edge-rules-后的附加验收)
- [ ] T20/T23/T26 的远端部分通过：探针反映 DB/双监听、整体重启恢复、两入口关闭与在途事务幂等恢复；没有半运行状态被算作健康。
- [ ] 重启/重部署后持久化正确，离线积压恢复、重复处理和兼容版本回滚均有证据。
- [ ] 只有可追溯合成数据；无真实 HealthKit 配对、无个人数据库迁入。
- [ ] 没有 Gateway/模型 runtime/Provider key，模型调用为 0；确定性模板未被标成云推理。
- [ ] 账单范围、运行成本和后续停止方式已说明；不存在“健康检查通过即持续健康”的结论。
- [ ] 交付注明 Internal Alpha 合成环境；RW3–RW6、真实数据、模型调用和 Beta 发布均未获自动授权。

**本包结束即为首轮停点。等待用户确认后再进入任何后续包。**
