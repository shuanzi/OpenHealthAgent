#!/usr/bin/env bash
set -euo pipefail

OPENCLAW_HOME="${OPENCLAW_HOME:-$HOME/.openclaw}"
WORKSPACE="${OPENCLAW_WORKSPACE:-$OPENCLAW_HOME/workspace}"
REMOVE_ENV="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --home) OPENCLAW_HOME="$2"; shift 2 ;;
    --workspace) WORKSPACE="$2"; shift 2 ;;
    --remove-env) REMOVE_ENV="true"; shift ;;
    -h|--help)
      echo "Usage: $0 [--workspace PATH] [--remove-env]"
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

WORKSPACE="${WORKSPACE/#\~/$HOME}"
OPENCLAW_HOME="${OPENCLAW_HOME/#\~/$HOME}"

rm -rf "$WORKSPACE/skills/openclaw-health" "$WORKSPACE/openclaw-health" "$WORKSPACE/bin/healthctl.py"

# Remove appended blocks from AGENTS/TOOLS/MEMORY when present.
for f in AGENTS.md TOOLS.md MEMORY.md; do
  p="$WORKSPACE/$f"
  if [[ -f "$p" ]]; then
    perl -0pi -e 's#\n?<!-- BEGIN openclaw-health -->.*?<!-- END openclaw-health -->\n?#\n#s' "$p"
  fi
done

if [[ "$REMOVE_ENV" == "true" ]]; then
  rm -f "$OPENCLAW_HOME/openclaw-health.env"
fi

echo "Removed openclaw-health files from workspace: $WORKSPACE"
