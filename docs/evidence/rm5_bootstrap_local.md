---
evidence_id: rm5-bootstrap-local-2026-11-12
work_packages: [RM5]
checked_at: '2026-11-12T20:01:18+08:00'
code_baseline: 17cb24c19b73fded3a445c538c4498711e55fcc8
worktree_state: dirty
change_manifest: docs/evidence/rm5_bootstrap_local_manifest.json
environment: macOS / Docker 29.8.2 / linux-amd64 runtime；独立内部网络和临时卷
data_class: 合成信封、一次性随机凭据；零模型调用、零 Railway 操作
commands:
  - command: python scripts/rm5_local_check.py --bootstrap-only --report /tmp/oha-rm5-bootstrap-red.json（修复前）
    result: FAIL
    exit_code: 1
  - command: python scripts/rm5_local_check.py --bootstrap-only --report /tmp/oha-rm5-bootstrap-green.json（修复后）
    result: PASS
    exit_code: 0
  - command: python -m pytest -q scripts/test_rm_core_session.py
    result: PASS
    exit_code: 0
  - command: make docs-check（现有 Python 3.12 虚拟环境）
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 本报告 PASS 仅指初始化修复和本地 relay 正常流程；RM5 整包仍 PARTIAL。
  - 容器夹具重现远端观察到的 lost+found 布局，未重新创建或挂载 Railway 卷。
  - 合成协议客户端预生成合法签名 A2；本轮不证明实体 iPhone、Mac SQLCipher 或独立 worker 的全链路。
  - 日志与本地镜像扫描未检出哨兵，不证明平台 builds 从未取得 sealed 值。
  - 新提交的远端固定 SHA、初始化和 HTTPS 验收均未执行；旧项目卷最终回收与账单待核实。
---

# RM5 初始化修复与本地验证

修复前，在新 Docker 卷中重现 root:root、0755 的挂载根及空的 root:root `lost+found`，原初始化器按预期拒绝，复现[上一轮远端阻断](rm5_railway_volume_gate.md)。修复后同布局通过，正常服务以 UID/GID 10001 运行。既有远端记录保持不变。

## 修改与验证

初始化器保留平台根目录及 `lost+found`，独占新建 `/data/queue`，仅将此目录设为 10001:10001、0700；降权后调用原队列初始化。runtime 和 admin 的默认路径保持一致，队列数据库、WAL 和运行锁均在该子目录。旧根目录数据库不迁移、不覆盖；重复初始化及已有 queue 即使为空也拒绝。

[机器可读结果](rm5_bootstrap_local_results.json)记录：

- 21 种初始化条件：空卷和上述平台布局成功；其余 19 种错误身份、未知文件、错误权限、非空/伪造 `lost+found`、已有/符号链接 queue、缺挂载、嵌套挂载、只读卷等被拒绝。拒绝前后比对目录结构、所有权、权限及文件内容散列，保持不变。
- 两种成功布局均拒绝重复初始化，并可由非 root 正常打开队列；平台目录内容及权限保留。
- 内部 Docker 网络中的真实 relay 接受合法 HMAC 上传、返回 A1；独立只读 SQLite 连接确认 queued 密文及预留回执空间已持久保存。
- 正常 claim 后提交合法签名 A2，状态为 committed；HTTP 返回对应回执，独立连接确认密文已释放、回执已落盘。数据库完整性及 WAL 检查通过。
- 匿名 `/healthz` 正常；缺 HMAC、错误角色和即时 nonce 重放被拒绝。这里只重验与本轮运行相关的必要入口行为。
- 默认镜像为 runtime、USER=10001:10001，无 pytest/validation 入口。本地构建日志和镜像配置/文件层未检出一次性合成哨兵。
- 16 项核心验收入口测试通过，覆盖核心结果与安全/清理状态分开、未满足步骤不误报成功、拒绝后置命令等编排规则；不代表真机业务通过。

最初调试持久状态断言时，检查器错误地把 A1 前的回执列预期为 NULL；实际实现预留 `zeroblob(8192)`。已按既有实现与协议修正检查器，未为此修改业务行为。

本次变更集中于初始化器、relay 配置/admin 默认目录、容器检查入口及执行计划。`--bootstrap-only` 跳过原入口的过期注入、恢复和压力专项；旧完整入口保留，但本轮未运行。测试镜像保留供复查，临时容器、内部网络、卷及凭据文件已清理；Docker 名称回读无本轮遗留资源。

## 四类结论与后续条件

| 类别 | 结论 |
| --- | --- |
| 核心业务功能 | 本地 relay 正常 A1/claim/A2 PASS；本轮实体 iPhone HTTPS、Mac 原生处理和独立 worker NOT_RUN。既有 Mac 正常闭环 PASS 保留引用，不重复宣称新结果 |
| 安全门禁 | 本地初始化保护、非 root、HMAC/即时防重放及镜像检查 PASS；远端 G02/G03 待新审核提交和恢复窗口 |
| 后置的异常与恢复 | 用户要求后置；未执行断网、崩溃/重启、重部署持久性、业务重复/冲突、回执丢失、租约到期、过期重投、容量及睡眠测试 |
| 运维与清理 | 本轮无云资源/授权/费用变更，模型调用 0；临时本地资源已回收。上轮平台卷回收和最终账单未在此轮核实 |

下一步先审查新提交；原生真机编排应复用已有 XCTest 控件定位，并把准备、业务与清理结果分开。恢复远端窗口后，先验证实际固定 SHA、初始化及非 root 服务，再安排手机操作。合成预检身份与实际手机身份分开登记，撤销预检凭据后进入 C01–C06。未经恢复窗口确认，本轮不重建资源、不部署 Railway；未满足原工作包全部条件，RM5 不标完成。
