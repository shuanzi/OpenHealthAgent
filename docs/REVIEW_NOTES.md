# REVIEW_NOTES.md

## v2 review result

v2 had a structural issue: it installed OpenClaw bootstrap files inside `~/.openclaw/modules/openclaw-health/`. Current OpenClaw workspace docs say the bootstrap files are expected inside the active agent workspace root. Therefore v2's copied `AGENTS.md`, `IDENTITY.md`, and `TOOLS.md` would be discoverable as module docs, but not necessarily injected into the active agent session.

## v3 fix

v3 installs into a target workspace:

```text
<workspace>/AGENTS.md
<workspace>/SOUL.md
<workspace>/IDENTITY.md
<workspace>/TOOLS.md
<workspace>/USER.md
<workspace>/HEARTBEAT.md
<workspace>/MEMORY.md
<workspace>/skills/openclaw-health/SKILL.md
<workspace>/bin/healthctl.py
<workspace>/openclaw-health/...
```

The installer accepts both:

```text
--agent-id
--workspace
```

This matches multi-agent setups where every agent has its own workspace and state directory.

## Tool registration caveat

`TOOLS.md` is guidance, not a function-tool registry. v3 therefore uses a workspace skill plus a local command client (`bin/healthctl.py`) that can be invoked through OpenClaw's built-in `exec` tool.

If a true typed function tool is required later, implement it as an OpenClaw plugin or MCP tool instead of relying on `health_tools.json`.

## Cron caveat

Workflow YAML files are not assumed to be auto-loaded. v3 uses `openclaw cron add` with `--agent <agentId>` and isolated session jobs. Routine prompts are stored as reference text under `openclaw-health/workflows/`.
