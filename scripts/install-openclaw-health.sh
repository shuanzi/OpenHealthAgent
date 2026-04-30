#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Load local .env if present. Keep existing exported env higher priority.
if [[ -f "$ROOT_DIR/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$ROOT_DIR/.env"
  set +a
fi

OPENCLAW_HOME="${OPENCLAW_HOME:-$HOME/.openclaw}"
AGENT_ID="${OPENCLAW_AGENT_ID:-main}"
WORKSPACE="${OPENCLAW_WORKSPACE:-$OPENCLAW_HOME/workspace}"
MODE="${OPENCLAW_HEALTH_INSTALL_MODE:-patch}"
CREATE_AGENT="false"
REPLACE_BOOTSTRAP="false"
INSTALL_CRON="${OPENCLAW_HEALTH_INSTALL_CRON:-false}"
API_BASE="${OPENCLAW_HEALTH_API_BASE:-http://127.0.0.1:8787}"
API_KEY="${OPENCLAW_HEALTH_API_KEY:-change-me}"
TIMEZONE="${OPENCLAW_HEALTH_TIMEZONE:-Asia/Singapore}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --home) OPENCLAW_HOME="$2"; shift 2 ;;
    --agent-id) AGENT_ID="$2"; shift 2 ;;
    --workspace) WORKSPACE="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;;
    --create-agent) CREATE_AGENT="true"; shift ;;
    --replace-bootstrap) REPLACE_BOOTSTRAP="true"; shift ;;
    --api-base) API_BASE="$2"; shift 2 ;;
    --api-key) API_KEY="$2"; shift 2 ;;
    --tz|--timezone) TIMEZONE="$2"; shift 2 ;;
    --install-cron) INSTALL_CRON="true"; shift ;;
    -h|--help)
      cat <<USAGE
Usage: $0 [options]

Options:
  --home PATH             OpenClaw state dir, default ~/.openclaw
  --agent-id ID           Target agent id, default main
  --workspace PATH        Target agent workspace root
  --mode patch|dedicated  patch existing workspace or dedicated health workspace
  --create-agent          Run 'openclaw agents add <id> --workspace <path>' when possible
  --replace-bootstrap     In patch mode, replace root bootstrap files after backup
  --api-base URL          openclaw-health server base URL
  --api-key KEY           openclaw-health server API key
  --tz TZ                 Timezone for generated config
  --install-cron          Also run cron registration script
USAGE
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ "$MODE" != "patch" && "$MODE" != "dedicated" ]]; then
  echo "ERROR: --mode must be patch or dedicated" >&2
  exit 1
fi

OPENCLAW_HOME="${OPENCLAW_HOME/#\~/$HOME}"
WORKSPACE="${WORKSPACE/#\~/$HOME}"

TEMPLATE="$ROOT_DIR/workspace-template"
mkdir -p "$OPENCLAW_HOME" "$WORKSPACE"

backup_file() {
  local f="$1"
  if [[ -f "$f" ]]; then
    cp "$f" "$f.bak.$(date +%Y%m%d%H%M%S)"
  fi
}

install_or_patch_file() {
  local src="$1"
  local dest="$2"
  local name
  name="$(basename "$dest")"

  if [[ "$MODE" == "dedicated" || "$REPLACE_BOOTSTRAP" == "true" ]]; then
    backup_file "$dest"
    cp "$src" "$dest"
    return
  fi

  # patch mode: create missing root bootstrap file; otherwise leave existing content intact.
  if [[ ! -f "$dest" ]]; then
    cp "$src" "$dest"
  else
    case "$name" in
      AGENTS.md)
        if ! grep -q "BEGIN openclaw-health" "$dest"; then
          cat >> "$dest" <<'BLOCK'

<!-- BEGIN openclaw-health -->
## openclaw-health

For Apple Health / Apple Watch health analysis, use the workspace skill `openclaw-health` and the local command `python3 bin/healthctl.py`.

Prefer `python3 bin/healthctl.py context --days 7` for multi-day health reasoning. Keep recommendations conservative and non-medical. Mention missing data explicitly.
<!-- END openclaw-health -->
BLOCK
        fi
        ;;
      TOOLS.md)
        if ! grep -q "BEGIN openclaw-health" "$dest"; then
          cat >> "$dest" <<'BLOCK'

<!-- BEGIN openclaw-health -->
## openclaw-health local client

Use from workspace root:

```bash
python3 bin/healthctl.py context --days 7
python3 bin/healthctl.py daily --date YYYY-MM-DD
python3 bin/healthctl.py workouts --days 7
python3 bin/healthctl.py sync-status
```

`TOOLS.md` is guidance only; it does not register function tools.
<!-- END openclaw-health -->
BLOCK
        fi
        ;;
      MEMORY.md)
        if ! grep -q "BEGIN openclaw-health" "$dest"; then
          cat >> "$dest" <<'BLOCK'

<!-- BEGIN openclaw-health -->
## openclaw-health memory policy

Store only durable health preferences, goals, and summaries. Do not store raw Apple Health exports, raw heart-rate samples, GPS route points, or API keys in memory.
<!-- END openclaw-health -->
BLOCK
        fi
        ;;
      *)
        # Keep existing SOUL/IDENTITY/USER/HEARTBEAT unchanged in patch mode.
        ;;
    esac
  fi
}

# Install active workspace assets.
mkdir -p "$WORKSPACE/openclaw-health" "$WORKSPACE/skills" "$WORKSPACE/bin"
rsync -a --delete "$TEMPLATE/openclaw-health/" "$WORKSPACE/openclaw-health/"
rsync -a --delete "$TEMPLATE/skills/openclaw-health" "$WORKSPACE/skills/"
cp "$TEMPLATE/bin/healthctl.py" "$WORKSPACE/bin/healthctl.py"
chmod +x "$WORKSPACE/bin/healthctl.py"

# Root bootstrap files.
for f in AGENTS.md SOUL.md IDENTITY.md TOOLS.md USER.md HEARTBEAT.md MEMORY.md .gitignore; do
  install_or_patch_file "$TEMPLATE/$f" "$WORKSPACE/$f"
done

# Store secrets outside workspace by default.
ENV_FILE="$OPENCLAW_HOME/openclaw-health.env"
if [[ ! -f "$ENV_FILE" ]]; then
  cat > "$ENV_FILE" <<EOF_ENV
OPENCLAW_HEALTH_API_BASE="$API_BASE"
OPENCLAW_HEALTH_API_KEY="$API_KEY"
OPENCLAW_HEALTH_TIMEZONE="$TIMEZONE"
EOF_ENV
  chmod 600 "$ENV_FILE" || true
else
  echo "Keeping existing $ENV_FILE"
fi

# Keep a non-secret local example inside workspace.
cp "$TEMPLATE/openclaw-health/.env.example" "$WORKSPACE/openclaw-health/.env.example"

# Optional OpenClaw CLI registration.
if [[ "$CREATE_AGENT" == "true" ]]; then
  if command -v openclaw >/dev/null 2>&1; then
    if [[ "$AGENT_ID" == "main" ]]; then
      echo "Skipping agents add for reserved/default agent id 'main'."
    else
      openclaw agents add "$AGENT_ID" --workspace "$WORKSPACE" --non-interactive || true
    fi
    openclaw agents set-identity --agent "$AGENT_ID" --workspace "$WORKSPACE" --from-identity || true
  else
    echo "WARN: openclaw CLI not found; skipped agent registration."
  fi
fi

if [[ "$INSTALL_CRON" == "true" ]]; then
  "$SCRIPT_DIR/register-openclaw-health-cron.sh" --agent-id "$AGENT_ID" --tz "$TIMEZONE"
fi
printf '%s\n' \
  "Installed openclaw-health workspace integration." \
  "" \
  "Agent ID:   $AGENT_ID" \
  "Workspace:  $WORKSPACE" \
  "Env file:   $ENV_FILE" \
  "Mode:       $MODE" \
  "" \
  "Next steps:" \
  "1. Ensure OpenClaw config points agent '$AGENT_ID' to workspace '$WORKSPACE'." \
  "2. Run: scripts/validate-openclaw-health.py --workspace \"$WORKSPACE\" --agent-id \"$AGENT_ID\"" \
  "3. Test from workspace: python3 bin/healthctl.py context --days 1"
