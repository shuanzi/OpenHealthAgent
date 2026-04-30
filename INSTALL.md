# INSTALL.md

## Install into current main workspace

```bash
cd openclaw-health-v3
cp .env.example .env
# edit .env
make install
make validate
```

## Install into a dedicated health agent workspace

```bash
scripts/install-openclaw-health.sh \
  --agent-id health \
  --workspace "$HOME/.openclaw/workspace-health" \
  --mode dedicated \
  --create-agent
```

This calls `openclaw agents add health --workspace ... --non-interactive` if the OpenClaw CLI is available.

## Install into an existing non-main agent

```bash
scripts/install-openclaw-health.sh \
  --agent-id personal \
  --workspace "$HOME/.openclaw/workspace-personal" \
  --mode patch
```

## Register cron jobs

Dry run first:

```bash
scripts/register-openclaw-health-cron.sh --agent-id main --tz Asia/Singapore --dry-run
```

Register with explicit delivery:

```bash
scripts/register-openclaw-health-cron.sh \
  --agent-id main \
  --tz Asia/Singapore \
  --announce \
  --channel telegram \
  --to "<target>"
```

## Validate server access

```bash
cd "$HOME/.openclaw/workspace"
python3 bin/healthctl.py health
python3 bin/healthctl.py context --days 1
```

## Important path rule

OpenClaw bootstrap files must be installed into the active agent workspace root, not into `~/.openclaw/modules`.
