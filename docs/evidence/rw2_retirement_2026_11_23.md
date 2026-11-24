---
evidence_id: rw2-retirement-2026-11-23
work_packages: [PD-S0]
checked_at: "2026-11-23"
code_baseline: 50f33994769d4881414c1070a667221f84f3d623
worktree_state: clean
environment: 本地 Git 工作树清理归档、Orca 内置浏览器 Railway Dashboard 与 Railway MCP 只读接口
data_class: synthetic
commands:
  - command: git -C ~/vibecoding/OpenHealthAgent worktree list
    result: PASS
    exit_code: 0
  - command: git -C ~/vibecoding/OpenHealthAgent status -sb
    result: PASS
    exit_code: 0
  - command: git -C ~/vibecoding/OpenHealthAgent branch -vv
    result: PASS
    exit_code: 0
  - command: python3 ~/orca/workspaces/agent-home-repo/OpenHealthAgent-开发/scripts/home_paths.py resolve OpenHealthAgent
    result: PASS
    exit_code: 0
observations:
  - channel: Orca 内置浏览器 Railway Dashboard、Architecture、Usage 与 Billing
    observed_at: "2026-11-23 23:34:04–23:37:57 CST"
    result: OBSERVED
    summary: 删前唯一 RW2 项目及两服务在线，提交 48 小时软删，删后 Dashboard 两次显示空活动列表；最终 View Project 链接为 0。
  - channel: Railway MCP list_projects
    observed_at: "2026-11-23 23:36:39 CST、23:37:57 CST"
    result: UNVERIFIED_ZERO_IN_MCP
    summary: 两次均仍返回 1 个可访问项目 openhealthagent，返回字段不含删除状态，双通道归零未达成。
result: PARTIAL
limitations:
  - Railway 页面执行的是 48 小时软删除，计划永久删除时间为 2026-11-25 23:36 CST；宽限期内 MCP 仍返回 1 个项目，不能报告双通道归零。
  - Nov 04 to Nov 24 计费周期尚未出账，最终账单与停止计费仍待确认；即时用量和 Current Bill 不能代替最终账单。
  - 底层物理存储擦除／物理卷回收无法由本次 UI 或 MCP 自证，个人自用后续只核实项目停机／删除与停止计费。
  - 11 月 15 日手机结果窗口的旧卷实例删除、物理回收与最终账单保持 NOT_VERIFIED，原运维超窗及整包 PARTIAL 不变。
  - 本记录归档已有浏览器／MCP 观察及清理报告，本轮文档检查未重新操作 Railway，也未运行应用业务测试。
---

# RW2 软删退役与本地 Worktree 清理归档

2026-11-23，Part A 本地备份与清理已完成；Part B 旧全云合成 RW2（`openhealthagent`）已提交 48 小时软删除。Dashboard 空列表已观察到，MCP 两次仍列出该项目，故本记录整体保持 **`PARTIAL`**。本记录支持 [0007 个人自用精简路线](../decisions/0007-personal-daily-v1-scope.md)，不改写 RW2 原合成验收 `PASS` 或其他窗口的历史结论。

来源为本地 `/tmp/railway-rw2-retirement-20261123.md` 与 `~/Documents/code/.worktree-archive/2026-11-23/stage0-partA-report.md`，后者的审计产物保存在同一归档目录。本轮核对两份报告，并重新读取归档文件的字节数与 SHA-256；浏览器和 MCP 时间线是原报告的实际观察，不把它们写成 shell 成功退出码。下文时间均为 CST／UTC+08:00。

## Part A：本地 Worktree 备份与清理结果

两处未入库本地改动在删除前备份至 `~/Documents/code/.worktree-archive/2026-11-23/`：

- 备份 A 来自旧 `OpenHealthAgent-infra-mc0-mc1` 工作树：11 个已跟踪文件的完整 binary/full-index diff 与 17 个未跟踪文件。无 staged diff；补丁非空，原清理记录的 `git apply --check --reverse` 通过。tar 列表恰为 17 项，成员路径与原列表一致，解压流 SHA-256 与源文件一致；正式归档用 `COPYFILE_DISABLE=1` 排除了 AppleDouble 附加条目。
- 备份 B 来自旧 `OpenHealthAgent-rw4-remote-prep` 工作树：`relay_mac_independent_review.md` 源文件与备份均为 21733 字节，SHA-256 一致。删除前两处 HEAD、status、diff、未跟踪列表及摘要均与已校验备份一致，详见归档内 `backup-validation.json`。

以下数值来自 Part A 报告，本轮直接读取这 10 个归档产物，逐项核对全部匹配。文件名均相对于上述归档目录；报告中的原始个人路径不复制到仓库。

| 归档产物 | 字节数 | SHA-256 |
| --- | ---: | --- |
| `backup-validation.json` | 3818 | `2c99f5aa8a57f760c92fc8a71f0f41493115550562136ed50d5f21e6fc3f26ec` |
| `cleanup-record.json` | 8064 | `594037e781ef11281492ab933022a8cdf1d53db6424ef12de83732d4030d49f7` |
| `final-acceptance.txt` | 602 | `a5ae539568c2a9b2e392024c38932710a567e9930bdde9236bd51f9e292e317e` |
| `main-and-branches-record.json` | 35037 | `6c8612887ea9f4355f5aa8bd82f04647af27f5816918ca441dd0d9389d10a7bd` |
| `manifest.txt` | 2888 | `07a1bae18985acb19d7c519c55a3e635a242f2d96aa51a9863f9b1e9aa992abf` |
| `mc0-mc1-tracked.patch` | 23409 | `34c02c87100020bc2a68ecf06eb9005c7b585ae7e30c83468e8bd6dcc8c81722` |
| `mc0-mc1-untracked-files.list0` | 636 | `8c7bb530666840cf3d19f7c064191280d205960024aec5bf5a2d60e011da0953` |
| `mc0-mc1-untracked.tar.gz` | 27109 | `197f81c53d297fab97b2d3d9cb8d0932b099e48fb9e3b08f4a0e0d20e4198074` |
| `relay_mac_independent_review.md` | 21733 | `2add1d608d50b77b123731c6ab6d428fb5bc4b041d9c7a1251be886bcdb4b48d` |
| `worktree-verification.json` | 16177 | `b3bd5c6860399bfdaecde2131da411110998f92041bc02739c5bfeb82792e84d` |

19 个副 worktree 已全部移除，无跳过项。17 个普通工作树在删除前 `git status --porcelain` 均为空，全部 19 个 HEAD 均核实为 `origin/main` 祖先。忽略文件仅为 `.pytest_cache`、`.ruff_cache` 和 `__pycache__/*.pyc` 生成缓存。17 个普通工作树使用不带 `--force` 的 `git worktree remove`；仅完成备份的两个工作树使用 `--force`，随后 `worktree prune` 成功。完整目录清单与逐项结果保存在 `cleanup-record.json` 和 `worktree-verification.json`。

40 个已合入 `origin/main` 的旧本地分支均以 `git branch -d` 安全删除，**零 `-D`**。其中 6 个因旧 feature upstream 落后而首次被 `-d` 拒绝；再次确认均已合入且 `HEAD = main = origin/main` 后，解除其旧 upstream，再由 `-d` 按当前 main 检查并删除。原 tip、upstream、拒绝与成功输出均保存在 `main-and-branches-record.json`，没有强删未合入提交。

主目录 `~/vibecoding/OpenHealthAgent` 已快进到 `50f33994769d4881414c1070a667221f84f3d623`，包含 PR #47。Part A 结束时仅剩干净 `main`。归档的四项最终命令均退出 0，本轮在创建文档工作树之前再次执行，结果相同：

```text
git worktree list → ~/vibecoding/OpenHealthAgent 50f3399 [main]
git status -sb → ## main...origin/main
git branch -vv → * main 50f3399 [origin/main] Merge pull request #47 from shuanzi/codex/railway-followup-2026-11-23
home_paths.py resolve OpenHealthAgent → ~/vibecoding/OpenHealthAgent
```

front matter 的 `worktree_state: clean` 指上述主目录与清理结束快照。随后本轮从相同 `origin/main` 新建分支 `codex/stage0-adr0007`，工作树为 `~/vibecoding/.worktree/OpenHealthAgent-stage0-adr007`，共享入口只读检查返回“无需初始化共享入口”（本轮文档静态校验在独立文档分支执行，不改变上述 50f3399 主目录清理快照）。19 个旧副工作树的清理数不包含这个后建工作树。

## Part B：旧 RW2（openhealthagent）软删退役记录

### 删前核对

| 时间（2026-11-23 CST） | 通道 | 实际观察 |
| --- | --- | --- |
| 23:34:04 | Dashboard | 唯一活动项目为 `openhealthagent`，描述 `RW2 synthetic acceptance`；Trial 为 `11 days or $4.30`。 |
| 删除前 | Railway MCP `list_projects` | 返回 1 个项目 `openhealthagent`。 |
| 删除前 | Architecture | 环境为 `synthetic`，`health-worker` 与 `health-server` 均 Online，`2/2 services online`。 |
| 23:35:01 | Workspace Usage | 周期 `Nov 04 to Nov 24`；`Current Usage $0.70`、RW2 Current Cost `$0.6963`、`Current Bill $0.00`、`Credits Available $5.00`。额度与剩余 Trial 余额含义不同。 |

Usage 中其他历史项目条目只代表费用记录，本轮没有操作其他项目。

### 软删操作

23:36:11 的确认对话框核对项目名、services／environments／data 范围及 48 小时宽限期。输入项目名后，**23:36:24** 提交 Delete，**23:36:25** 读回 `Project will be deleted on 2026-11-25 23:36`，页面自动返回 Dashboard，提示正在删除且 48 小时内可取消。未执行 Delete Immediately 或 force delete，也未新建资源或修改 Billing、支付方式、GitHub App、SSH key。

### 删后双通道对比

| 时间（2026-11-23 CST） | 通道 | 实际观察与边界 |
| --- | --- | --- |
| 23:36:39 | Railway MCP `list_projects` | 仍返回 1 个可访问项目 `openhealthagent`，无删除状态字段。 |
| 23:36:55 | Dashboard 刷新 | 无活动项目卡片，显示 `Create a New Project` 空状态；页面无字面 `0 Projects` 标签。 |
| 23:37:08 | Workspace Usage | Current Usage `$0.70`、RW2 `$0.6963`、Current Bill `$0.00`、Credits Available `$5.00`；RW2 名称由可点击链接变为标题，未观察到删除日期文字。 |
| 23:37:35 | Workspace Billing | Trial Workspace，包含 `$5` 信用额度；Billing History 为 `No billing history found`。 |
| 23:37:57 | Railway MCP 复查 | 第二次仍返回 1 个 `openhealthagent`，不能解释为零项目，也不能单凭列表认定服务仍运行。 |
| 23:37:57 | Dashboard 最终复查 | 仍为空活动列表，DOM 的 `View Project` 链接数为 0；Trial 仍为 `11 days or $4.30`。 |

MCP 与 Dashboard 的差异可能与软删宽限期或接口列举语义有关，但工具未提供状态字段，该解释仅为推断。**软删已确认，双通道零项目验收未通过**，不能以页面空列表替代 MCP 归零、永久删除或停止计费证明。

## 本轮文档校验与未完成项

本轮只新增本记录及 ADR 0007，并更新 `STATUS.md`、`decision_links.md`、`README.md`、`catalog.yaml` 与根 `AGENTS.md`。以下三项静态校验在独立文档分支 `codex/stage0-adr0007`（工作树 `~/vibecoding/.worktree/OpenHealthAgent-stage0-adr007`）上单独执行，与 front matter 中 `50f3399` 干净主目录的 Part A 清理命令及快照分开记录。校验使用 `/tmp` 下独立 CPython 3.12 uv 虚拟环境，设置 `PYTHONDONTWRITEBYTECODE=1` 与 `PYTEST_ADDOPTS=-p no:cacheprovider`，隔离环境用后清理。文档检查不替代业务验收。

本次复跑 `make docs-check` 退出 0：183 份 Markdown、1182 个本地链接、21 对镜像与 28 个工作包通过，33 项文档测试、P0 smoke 与 P6 静态验收检查通过。`make contract-mirrors` 与 `python3 scripts/docs_check.py --changed` 均退出 0。7 个文件的个人绝对路径与指定敏感资源标识扫描为零命中（`rg` 退出 1）；`git diff --check` 退出 0。这些结果只证明本轮文档与既有静态门禁通过，不提升 Railway 清理或历史整包结论。

后续只保留以下收口事项：

1. `2026-11-25 23:36 CST` 宽限期满后复核 Dashboard 与 MCP 项目列表及删除状态，不能提前认定永久删除。
2. `Nov 04 to Nov 24` 计费周期结束后核对最终账单与停止计费。删前后即时用量相同、Current Bill 为零及无账单历史均不足以完成此项。
3. 底层物理擦除无法由 UI／MCP 自证；按 ADR 0007 接受平台可见性和逻辑删除边界，不将不可自证项作为个人日常前置。11 月 15 日结果窗口的[原报告](phone_results_railway_window.md)及[只读续报](phone_results_railway_followup_2026_11_23.md)仍保留卷实例删除、物理回收和账单 `NOT_VERIFIED`、超窗与整包 `PARTIAL`。
