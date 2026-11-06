# RW0 平台与构建基线

核对日期为 2026-11-06，起点为已合并 PR #11 的 `4d1cd84`。新工作区基于同步后的 main。首轮目标见[运行合同](../../contracts/post_p6_railway_synthetic.md)。

| 核对项 | 核对结果与下一步 |
| --- | --- |
| Workspace、服务和域名 | Railway 连接器返回 1 个个人 workspace，项目列表及该 workspace 的项目计数均为 0。RW0 未新建项目。 |
| R1 合成范围 | 单个 synthetic 环境，2 个服务、1 个独占卷，合成设备、确定性模板。无真实配对、无模型或 Provider。 |
| R2 区域与资源 | 首选新加坡。具体区域容量、可挂载卷大小、非 root 写权限、重启行为，以及服务来源/registry 读取权限，在有目标服务后回读。应用缺挂载或不可写时必须退出。 |
| R3 费用与停止 | Hobby 公开标价为每月 5 美元，含等值用量。现有管理连接未返回账户套餐、付款状态或可用额度。10 美元提醒与 20 美元 workspace compute hard limit 为规划值；RW2 在创建可计费资源前核实实际套餐、余额/付款能力及整个 workspace 的预算影响。若不能落实预算则暂缓部署。[官方套餐](https://docs.railway.com/pricing/plans) |
| Edge Rules | 目标为 0 条启用规则。实际套餐权益、功能开关和规则额度未知。RW2 记录上限、已用、剩余和已启用条数；缺少编辑权限是证据缺口。RW0 不为读数升级套餐或绑定域名。[官方规则](https://docs.railway.com/networking/edge-rules) |
| 公网与私网 | 域名只能映射 8080；平台部署探针须真实访问该端口。8787 与 worker 无公网映射。公网、同环境直连及两个探针分别取证。官方代理限制不保证原合同的慢请求头期限。[公网限制](https://docs.railway.com/networking/public-networking/specs-and-limits) |
| 数据卷与发版 | 镜像优先 UID 10001，挂载后才初始化。Railway 文档说明非 root 容器可能无法写卷，RW2 实测；若需要长期 root 须裁决，禁止静默回退。备份、停止后保留、日志及 tracing 均需以实际服务回读。[卷说明](https://docs.railway.com/volumes/reference) |
| 构建与复用 | MC0/MC1 worktree 仍有未提交改动，旧镜像为 arm64。沿用其已核对的带 digest 的 Python 3.12 和 Node 24 镜像来源，两者 manifest 均列出 linux/amd64。仅复用其最小 COPY 范围和非 root 原则；原 NGINX、单监听 app、secret file 和本地 token 策略不作为 Railway 的实现。 |

付款、区域、配额、平台资源限制、运行时日志与 Edge 的外部行为都需要单独核实。合成部署不能代替 P6 发布验收。敏感值只经受控平台或本地临时运行配置传递，不入镜像、Git、报告或命令行。
