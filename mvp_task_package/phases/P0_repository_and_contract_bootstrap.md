# P0. 仓库与契约启动

## 目标

建立可让 Codex 持续工作的工程基础：monorepo、文档入口、API / schema / fixture 契约、测试命令、范围保护。

## 可改范围

允许修改：

```text
monorepo 目录结构
包管理工具
测试框架
代码风格配置
本地运行脚本
```

不得修改：

```text
MVP 范围
产品边界
隐私默认值
OpenClaw 只读策略
不做备份 / 不做云端 / 不做 Event Bus / 不做多用户
```

## 任务

1. 创建仓库结构：`apps/ios-healthbridge`、`services/health-server`、`packages/openclaw-health`、`contracts`、`fixtures`、`docs`。
2. 放入 OpenAPI、schema、数据映射、insight、security guardrails、fixture。
3. 建立最小测试命令：`make test` 或等价脚本。
4. 建立 `ASSUMPTIONS.md`，仅记录实现假设，不得新增产品能力。
5. 建立 `CHANGELOG.md` 和 `docs/decision_links.md`，引用 v0.7 confirmed 决策。

## 验收条件

```text
仓库可被 Codex 打开并理解阶段计划
契约文件齐备
fixture JSON 可被校验
OpenAPI 可被 lint 或 parse
schema 可在临时 SQLite 中 smoke test
make test 或等价命令存在
```

## 测试方式

```text
json schema / fixture parse
OpenAPI parse
schema smoke migration
文档链接检查
scope guardrail 文本检查
```

## 阶段完成输出

```text
仓库结构
基础文档
测试命令
P0 acceptance checklist
```
