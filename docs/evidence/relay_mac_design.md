---
evidence_id: relay-mac-document-design-2026-11-07
work_packages: [DOC-RM]
checked_at: '2026-11-07T23:50:34+08:00'
code_baseline: 23fad417135a8b1c59ed54ab2a007336f2434764
worktree_state: dirty
change_manifest: docs/evidence/relay_mac_design_manifest.json
environment: macOS；codex/rw4-remote-prep；Python 3.12 隔离依赖；仅文档检查
data_class: 未读取健康数据；未生成业务 payload；模型调用 0
commands:
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
  - command: Python SHA-256 对比任务开始文件快照与当前 git ls-files --cached --others --exclude-standard 文件集合
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅覆盖 DOC-RM 文档；RM1–RM5 均未实施或运行验收，没有当前签名 iPhone 证据。
  - 没有修改代码、配置或部署 Railway、调用模型；原 RW4 远端准备暂停，未完成条件不回填。
  - 工作区保留前轮代码改动；本报告不重新验证其业务行为或覆盖其历史证据。
  - 平台配额/余额未重新查询；实际费用、卷和构建行为须在 RM5 前重新核实。
  - 密码库互操作、Darwin SQLCipher 和 Keychain 是待验证实现条件，不由文档检查证明。
---

# 密文中转方案文档验收

## 完成内容与变更范围

新增[0005 架构决定](../decisions/0005-railway-ciphertext-relay-mac.md)、[架构与实现差异](../relay_mac_architecture.md)、[根中转合同](../../contracts/post_p6_ciphertext_relay.md)及兼容镜像、[RM 工作包与 R01–R22](../../mvp_task_package/post_p6/relay_mac/README.md)。协议集中维护配对/密钥归属、信封与回执签名、两级确认、持久事务、Outbox 归属/保留、TTL 与容量、租约/幂等及删除边界。

同步更新 STATUS、导航、决策索引、AGENTS、架构地图、假设及维护分类。原三份全云方案、存储方案、ADR0001–0004、RW4 合同/包和远端准备增加范围标记，正文历史依据保留。原四服务两卷部署暂停，新路线远端资源在 RM5 重新准备和确认。

本轮文件清单及 SHA-256 见[变更 manifest](relay_mac_design_manifest.json)。manifest 仅覆盖相对任务开始快照的文档变化，不把前轮未提交代码计入本次交付；报告与 manifest 自身不自哈希。

## 验证证据

文档检查通过分类、来源、文件/标题链接、状态证据和合同镜像；检查器 33 项正反例通过，既有 P0 smoke 与 P6 文档/结构门槛通过。它们不是新中转协议的业务测试，不表示 P6 发布就绪。

以任务开始时 303 个受 Git 管理或未忽略文件的 SHA-256 快照对比当前文件：192 个既有非文档文件逐字节未变；29 个既有 evidence 文件全部未变。新增/修改范围只有 Markdown、docs/catalog.yaml 与本报告的文档 manifest；没有删除文件。既有 Makefile、Swift/Python/Node 代码、Dockerfile、compose 和测试脚本保持任务开始状态。

人工核对了 A1 不能释放手机队列、A2 不依赖分析完成、云端不持有正文解密/回执私钥、过期/404 不是确认、同批次新信封去重、错归属拒绝、旧方案未验收项保留及实现停点。官方密码规范和平台说明的引用在新架构及合同中；算法和系统兼容仍须执行 RM1。

## 未完成事项与结论

DOC-RM 的文档条件满足。RM1–RM5、真实设备、真实数据和模型接入均未开始；本次没有业务运行结果。下一步按 RM1–RM4 本地合成顺序等待用户实施指令；RM5 在本地通过后准备可审阅配置、预算及回收清单，再取得部署确认。

未触碰本轮禁止范围。原 RW4 的远端、构建隔离和签名设备缺口仍保留；不因新路线采用密文队列宣称旧 RW4 整包完成。
