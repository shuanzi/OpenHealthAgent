---
evidence_id: pd-s2a-backend-m1-m2-2026-11-29
work_packages: [PD-S2A]
checked_at: "2026-11-30"
code_baseline: 21e440ea18bcc8fd7d7dca2a3d11bae553e67ac0
worktree_state: dirty
change_manifest: docs/evidence/pd_s2a_backend_m1_m2_2026_11_29_manifest.json
environment: macOS Darwin arm64，原生 CPython 3.12.13，SQLCipher 4.20.0 community，独立测试环境
data_class: 纯合成临时仓库与 MemoryKeys 故障注入；零个人健康数据、零模型、零 HealthKit 写入
commands:
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" make docs-check
    result: PASS
    exit_code: 0
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" make contract-mirrors
    result: PASS
    exit_code: 0
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" python3 -B scripts/docs_check.py --changed
    result: PASS
    exit_code: 0
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" make health-server-check
    result: PASS
    exit_code: 0
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" python3 -B -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests
    result: PASS
    exit_code: 0
  - command: env PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS="-p no:cacheprovider" python3 -B -m pytest -q -c /dev/null --noconftest <独立评审目录>/test_review53.py
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
  - command: git status --short
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 本报告覆盖文档、Mac 后端及自动化；原生桌面界面与实际签名运行需单独验收。
  - 所有仓库、凭据和健康记录均为临时合成材料，未操作个人数据仓库或启用模型。
  - 原生 SQLCipher 使用实际加密连接；Keychain 暂停使用 MemoryKeys 注入，不冒称实际锁屏验收。
  - 冷启动无摘要时 fail closed；恢复密钥后须先完成 owner 绑定与配置一致性校验。
  - 配置恢复须依据事务状态与失败原因；issue 路径冲突必须保留胜方文件并选择新空闲路径，不向占用路径 rotate；未承诺跨 DB 与文件系统的分布式原子事务。
  - 缺失或异常的历史时区按 UTC 展示，样本及训练偏移、日汇总时区为 null，不能复原未保存的信息。
---

# PD-S2A 后端里程碑 1–2 验收与复审修订

本报告覆盖 [ADR 0008](../decisions/0008-personal-daily-s2-mac-app-and-briefings.md)、[桌面只读协议](/contracts/local_desktop_read_v2.md)、十个本机 GET 端点、独立凭据、短时只读快照与对应自动化。当前验证结果以本文校验表为准，源码摘要见 manifest；桌面实际运行属于独立集成验收。

## 修订与可观察行为

| 复审项 | 修订及回归 |
| --- | --- |
| Blocker：正式 HTTP 查询串被拒绝 | Mac 专用协议沿用公共请求头大小与超时边界，放行 v2 查询串到 ASGI；真实 TCP 测试覆盖十个端点、敏感 query、Keyset、删除数据及 200 行大页与入库并发。Relay 协议不改动。 |
| Major 1：冷启动永久跳过绑定 | 显式未绑定态由独立锁串行保护；v1、v2 和消费入口在解锁后先补做完整绑定，再开放仓库；新仓库与已有配置冲突均有回归。 |
| Major 2：配置早于 DB 提交 | 临时配置先校验并 fsync，明确区分未开始、已回滚、已提交与 COMMIT 结果未知；只在确认提交及刷新后发布，提交后失败或未知结果保留 0600 暂存并提示恢复。issue 排他硬链接不撤销旧凭据，仅 rotate 替换并撤销旧凭据；路径竞争失败保留胜方文件并要求新空闲路径。 |
| Major 4：异常历史时区使整页失败 | 可选偏移先验证，不识别时按 UTC 展示、偏移为 null；同一响应中的正常行继续使用原偏移。覆盖样本、七分期及训练。 |
| Minor 2：2A 运维出处缺失 | ADR 补齐免费 Personal Team 到期前续签、12 月 1 日账单复核和独立分支排查 iOS 提示，明确各自执行范围。 |
| Minor 3：路径与过程材料 | 删除内部过程稿及入口引用，长期文档使用仓库相对路径和通用环境说明，刷新文件摘要。 |
| Minor 4：响应头重复或影响旧接口 | v2 仅返回一个 no-store 与一个 nosniff；真实 TCP 与旧协议基线逐项比较 healthz/v1 状态、正文、响应头及查询拒绝。 |
| PR #53 P2：桌面摘要刷新影响 worker 租约响应 | 写事务仅在 owner 绑定或桌面凭据变更时刷新摘要并传播刷新错误；普通 claim、complete、release、accept 不依赖该刷新。回归覆盖刷新在提交前后出错时仍返回可用租约、重试 204、释放重领、完成与入库；桌面两种撤销入口继续验证回滚和提交后失效。 |
| PR #53 P3：日汇总透传非法历史偏移 | days 复用样本的严格偏移校验；Z 和合法单一数值偏移原样保留，非法文本、空白、越界或未知偏移为 null，同日多偏移仍为 null。契约仅定义样本偏移，不增加 IANA 名称支持。 |
| PR #53 复审 Minor：冷启动部分解锁时提前缓存桌面摘要 | 首次绑定提交成功后才填充摘要缓存。回归覆盖收件密钥仍不可用时状态页返回 401，完成绑定后返回 200，随后锁定时返回 200/paused_key。 |

`mac_store.py` 的正常桌面访问使用 mode=ro、query_only、temp_store=MEMORY、busy_timeout=5000 和 BEGIN DEFERRED，独立于 owner 写锁，SQL 预算为 5 秒。桌面凭据仅缓存活跃 SHA-256 摘要，正常 DB 实时核验撤销；仅 KeyUnavailable 允许摘要回退，合法状态页为 200/paused_key、数据页 503、错误 token 401。旧快照不会恢复已观察撤销的摘要。

配置签发先写入同目录 0600 临时文件并校验，再提交 DB。未开始或明确回滚时清理暂存，原文件及既有凭据状态不变，原有效 token 仍有效；COMMIT 成功后立即记录已提交，随后摘要刷新或发布失败时保留尚未发布的合法暂存；COMMIT 结果未知也保留暂存，不能将其描述为已回滚。issue 使用同目录原子排他硬链接，不撤销既有活跃凭据；仅 rotate 使用 os.replace 替换并撤销本仓库全部旧桌面凭据，未知结果时不推断旧 token 有效性。

普通提交后失败或原配置轮换中断仍可按原目标路径执行 rotate 恢复；issue 的 FileExistsError 使用专用提示，要求保留现有文件、选择新的空闲输出路径执行 rotate，或先 revoke 后用新路径 issue，不引导覆盖胜方配置。故障与并发测试断言了恢复提示、原文件字节和旧凭据状态；错误提示不输出 token、配置路径或健康信息。

桌面摘要刷新只影响 owner 绑定与桌面凭据 issue、rotate、批量 revoke 或指定 desktop_read 凭据 revoke；普通写事务不触发刷新。桌面变更仍保留四态处理，提交后刷新失败继续清空摘要缓存；撤销回滚保留旧凭据，撤销已提交后即使刷新失败也不能通过暂停缓存继续使用旧凭据。

查询保持三态、13 项指标、七睡眠分期与重叠区间合并；stand_hours 的 min 行除以 60，已归一化 h 行保持。未观察到的睡眠分期为 null。默认日表与明细可分页覆盖全库历史；显式完整区间才校验 366 天，趋势取该指标最近的已入库日。睡眠默认最新归属日，日期列表上限 365 并提示更早日期可显式查询。Workout 时长写入仍为整数秒，读 JSON 为 number/null。

## 校验结果

所有命令从仓库根目录、使用原生 Python 3.12 与 SQLCipher 环境运行，统一禁用字节码与 pytest 缓存。pytest 等缺失依赖通过 PYTHONPATH 只读补充自已有验证环境，SQLCipher 仍来自指定原生环境；不使用默认系统 Python，不向现有运行环境安装测试包。外部独立评审探针原地只读执行，其目录内容摘要在运行前后保持一致。

| 检查 | 结果 |
| --- | --- |
| 原生 mac_processor_tests 完整套件 | **392 passed，0 failed，0 skipped**；含原有 204 项与桌面 188 项，PR #53 后端退修累计新增 24 项永久回归 |
| PR #53 外部原探针 test_review53.py | **2 passed，0 failed，0 skipped**；探针及其目录未修改 |
| make health-server-check | **327 passed，0 failed，0 skipped** |
| make docs-check | 文档/链接/来源检查通过，检查器 **33 passed**，P0/P6 smoke 通过 |
| make contract-mirrors | **22 对**镜像字节一致 |
| docs_check.py --changed | 退出 0，提示已核对 |
| 文档路径与隐私正则扫描 | 全部候选 Markdown/YAML/JSON 文档的个人路径、用户名和内部标识 **0 命中** |
| git diff --check / git status --short | 退出 0；未提交、未推送 |

原生套件同时覆盖原有存储、消费、A2、任务与加密结果回归；桌面专项覆盖权限双向隔离、撤销、Host/Origin/query、限流、黑名单零泄露、20,001 心率聚合、全历史翻页、缺项与自然零、WAL 并发一致性及暂停分流。真实 TCP 使用正式 `local_server_config` 和随机 loopback 端口，无外部监听。

[合成 Wire JSON 夹具](pd_s2a_backend_wire_samples.json)包含十个路由和空库、删除缺值、历史缺时区、paused_key 共 15 组响应。它只含临时合成记录的白名单投影，测试检查禁止字段、私有 sentinel 和生产路径均不出现，可供原生客户端解码回归。

## 交付边界

文档与契约改动包括 ADR 0008、根桌面合同及字节一致镜像、文档入口、状态、运行说明、本报告及 manifest。后端改动位于 `services/health-server/health_server/`，测试位于 `scripts/mac_processor_tests/test_desktop_read.py`。文件摘要只记录本报告覆盖的后端与正式文档，不包含报告和 manifest 自身的哈希。

本次未修改 macOS App 或 iOS App 源码，未访问个人健康仓库，未部署、提交或推送。桌面 App 的实际签名运行、个人环境启用以及 ADR 中独立安排的运维事项均需对应证据，不由本后端报告替代。
