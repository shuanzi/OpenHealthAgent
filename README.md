# openclaw-health v3

v3 修正了 v2 的安装边界：OpenClaw 的 `AGENTS.md`、`IDENTITY.md`、`TOOLS.md`、`SOUL.md`、`USER.md`、`HEARTBEAT.md`、`MEMORY.md` 等 bootstrap 文件必须位于目标 agent 的 **workspace 根目录**，而不是 `~/.openclaw/modules/openclaw-health/`。

本包按 OpenClaw 当前 workspace / agentId / cron 规范改为：

```text
OpenClaw agent workspace
├─ AGENTS.md                 # agent 工作规则，session 启动时加载
├─ SOUL.md                   # persona / tone / boundaries
├─ IDENTITY.md               # agent 可见身份，可被 set-identity 读取
├─ TOOLS.md                  # 本地工具使用约定；不注册真实工具
├─ USER.md                   # 用户长期上下文，默认最小化
├─ HEARTBEAT.md              # heartbeat 小检查清单
├─ MEMORY.md                 # curated long-term memory
├─ skills/openclaw-health/   # workspace skill，教 agent 使用 healthctl
├─ bin/healthctl.py          # 无依赖本地 API client
└─ openclaw-health/          # 模块文档、模板、参考 tool spec、routine 文案
```

## 主要变化

1. 安装脚本必须指定或推断 `--workspace`。
2. 安装脚本支持 `--agent-id`，默认 `main`。
3. bootstrap 文件只安装到 workspace 根目录。
4. `~/.openclaw/modules` 不再作为激活路径，只可作为归档/包缓存。
5. `health_tools.json` 改成 reference，不再声称可以自动注册工具。
6. 真正可执行路径是 workspace skill + `bin/healthctl.py` + OpenClaw 内置 `exec` 工具。
7. routine 通过 `openclaw cron add ... --agent <agentId>` 注册，不再假设 workflow YAML 会被自动加载。

## 快速安装：补丁安装到现有 main workspace

```bash
cd openclaw-health-v3
cp .env.example .env
# 编辑 .env 里的 OPENCLAW_HEALTH_API_KEY
make install
```

等价于：

```bash
scripts/install-openclaw-health.sh \
  --agent-id main \
  --workspace "$HOME/.openclaw/workspace" \
  --mode patch
```

## 快速安装：创建专用 health agent workspace

```bash
scripts/install-openclaw-health.sh \
  --agent-id health \
  --workspace "$HOME/.openclaw/workspace-health" \
  --mode dedicated \
  --create-agent
```

## 注册 cron routine

```bash
scripts/register-openclaw-health-cron.sh \
  --agent-id main \
  --tz Asia/Singapore \
  --announce \
  --channel telegram \
  --to "<target>"
```

先 dry-run：

```bash
scripts/register-openclaw-health-cron.sh --agent-id main --tz Asia/Singapore --dry-run
```

## 校验

```bash
make validate
```

或指定 workspace：

```bash
scripts/validate-openclaw-health.py --workspace "$HOME/.openclaw/workspace" --agent-id main
```
