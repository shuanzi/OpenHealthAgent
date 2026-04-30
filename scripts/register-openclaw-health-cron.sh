#!/usr/bin/env bash
set -euo pipefail

AGENT_ID="${OPENCLAW_AGENT_ID:-main}"
TZ_NAME="${OPENCLAW_HEALTH_TIMEZONE:-Asia/Singapore}"
DRY_RUN="false"
ANNOUNCE="${OPENCLAW_HEALTH_CRON_ANNOUNCE:-false}"
CHANNEL="${OPENCLAW_HEALTH_CRON_CHANNEL:-}"
TO="${OPENCLAW_HEALTH_CRON_TO:-}"
MODEL="${OPENCLAW_HEALTH_CRON_MODEL:-}"
THINKING="${OPENCLAW_HEALTH_CRON_THINKING:-low}"
TIMEOUT="${OPENCLAW_HEALTH_CRON_TIMEOUT_SECONDS:-300}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent-id) AGENT_ID="$2"; shift 2 ;;
    --tz|--timezone) TZ_NAME="$2"; shift 2 ;;
    --dry-run) DRY_RUN="true"; shift ;;
    --announce) ANNOUNCE="true"; shift ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --to) TO="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --thinking) THINKING="$2"; shift 2 ;;
    --timeout-seconds) TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      cat <<USAGE
Usage: $0 [--agent-id ID] [--tz TZ] [--announce --channel CHANNEL --to TARGET] [--dry-run]

Registers OpenClaw cron jobs for openclaw-health.
Use --dry-run first.
USAGE
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if ! command -v openclaw >/dev/null 2>&1; then
  echo "ERROR: openclaw CLI not found in PATH" >&2
  exit 1
fi

common=(--session isolated --agent "$AGENT_ID" --thinking "$THINKING" --timeout-seconds "$TIMEOUT")
if [[ -n "$MODEL" ]]; then
  common+=(--model "$MODEL")
fi
if [[ "$ANNOUNCE" == "true" ]]; then
  common+=(--announce)
  if [[ -n "$CHANNEL" ]]; then common+=(--channel "$CHANNEL"); fi
  if [[ -n "$TO" ]]; then common+=(--to "$TO"); fi
fi

run_cmd() {
  if [[ "$DRY_RUN" == "true" ]]; then
    printf 'DRY-RUN:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

run_cmd openclaw cron add \
  --name "openclaw-health morning report" \
  --cron "30 7 * * *" \
  --tz "$TZ_NAME" \
  --message "openclaw-health morning routine: aggregate yesterday and today, fetch 7-day context, then produce yesterday's health summary and today's training/recovery suggestion. Use python3 bin/healthctl.py. Keep it concise and non-medical." \
  "${common[@]}"

run_cmd openclaw cron add \
  --name "openclaw-health evening check" \
  --cron "30 21 * * *" \
  --tz "$TZ_NAME" \
  --message "openclaw-health evening routine: aggregate today, fetch today's daily summary, check goal completion, and provide one low-friction suggestion only if useful. Use python3 bin/healthctl.py. If nothing actionable, reply NO_REPLY." \
  "${common[@]}"

run_cmd openclaw cron add \
  --name "openclaw-health weekly report" \
  --cron "30 20 * * 0" \
  --tz "$TZ_NAME" \
  --message "openclaw-health weekly routine: fetch 14-day context, compare this week with previous week, summarize activity, training load, sleep/recovery trends, notable changes, and one next-week recommendation. Use python3 bin/healthctl.py." \
  "${common[@]}"

run_cmd openclaw cron add \
  --name "openclaw-health data quality check" \
  --cron "0 10 * * *" \
  --tz "$TZ_NAME" \
  --message "openclaw-health data-quality routine: run sync-status and report only missing/stale key data that needs attention. If normal, reply NO_REPLY." \
  "${common[@]}"
