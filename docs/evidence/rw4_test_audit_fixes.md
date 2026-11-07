---
evidence_id: rw4-test-audit-fixes-2026-11-07
work_packages: [RW4]
checked_at: '2026-11-07T13:59:56+08:00'
code_baseline: b52c423885c4c8552d84ab1dc578af8af8e59efa
worktree_state: dirty
change_manifest: docs/evidence/rw4_test_audit_fixes_manifest.json
environment: macOS Python 3.12 隔离开发依赖环境；Docker Linux amd64 SQLCipher validation 镜像，无网络、只读挂载、临时测试目录
data_class: 临时合成仓库、随机测试凭据；模型调用 0
commands:
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make health-server-check
    result: PASS
    exit_code: 0
  - command: make rw4-storage-tests
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 本次只验证普通 Python 入口与完整加密 Python 套件，未运行完整 make test 的 iOS 和 OpenClaw 子任务；这些模块没有修改。
  - 未配置或部署 Railway，未读取真实健康数据；RW4 整包和真机验收范围不变。
  - 普通和加密套件各有一条上游 Starlette/httpx 弃用提示；无测试失败或跳过。
---

# RW4 测试入口与撤销审计修复

[PR #15](https://github.com/shuanzi/OpenHealthAgent/pull/15) 的两条意见均已复现并修复。开始时确认仓库和分支为 shuanzi/OpenHealthAgent / codex/rw4-storage-design，HEAD 与 PR 一致且工作树干净。编辑前再次核实时 PR 已合并为上列基线，因此在原 RW4 工作树从 origin/main 建立 codex/rw4-test-audit-fixes 继续处理。

## 普通测试与加密专项

仅安装 requirements-dev.txt 的 Python 3.12 环境执行 test_real_cipher_restart_and_wrong_key，旧入口报 SQLCipher driver unavailable，退出码 1。

Makefile 新增 health-server-check，make test 调用该入口并明确排除仅依赖真实 SQLCipher 的 test_rw4_storage.py。原文件中五个不需要驱动的配置拒绝用例移入 test_config.py，继续参与普通回归。rw4-storage-tests 保留全部 server/RW3 测试，不加自动 skip 或明文回退。

修复后已确认普通隔离依赖环境不存在 sqlcipher3，health-server-check **224 项通过**。make test 的命令展开确认调用该入口。独立 Linux 验证镜像的 rw4-storage-tests **240 项通过**，含全部 16 项实际加密测试和真实 30 秒超时占额用例；没有跳过。

## 服务凭据撤销审计

旧 revoke_credential 只插入撤销摘要，缺少合同要求的 operator 审计。新增 worker、reader、dispatch 三个受控命令用例及一个审计失败回滚用例，修复前全部失败。

修复在同一显式事务内写入撤销摘要和 credential.revoke / service_credential 审计，保留操作 UUID、operator、动作、资源类型与时间；不保存 token、token 摘要或健康内容。SQLCipher 触发器注入审计写入失败时，撤销记录也回滚，原凭据仍可用；移除故障后重试，两项写入一起成功。上述四项回归均包含在通过的 240 项测试中。

## 文件与范围

修改 [Makefile](../../Makefile)、[撤销实现](../../services/health-server/health_server/secure_auth.py)、[配置测试](../../services/health-server/tests/test_config.py)、[加密测试](../../services/health-server/tests/test_rw4_storage.py)，同步 [README](../../README.md)和 [runbook](../deployment/rw4_local_security.md)。文件摘要见[本次 manifest](rw4_test_audit_fixes_manifest.json)，原验收报告和 manifest 保留历史值。

文档检查通过：106 份 Markdown、545 个本地链接、15 对镜像；33 项检查器测试及 P0/P6 静态门槛通过。

两条反馈均已处理，无需进一步澄清。只用合成数据，零模型调用，无 Railway 操作；当前状态及后续验收限制见 [STATUS](../STATUS.md)。
