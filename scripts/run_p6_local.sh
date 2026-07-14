#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
ENV_FILE=${P6_ENV_FILE:-"$ROOT/.env.p6.local"}

if [ ! -f "$ENV_FILE" ]; then
  echo "缺少未提交配置：请复制 .env.example 为 .env.p6.local 并替换 secret。" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

: "${HEALTH_SERVER_ALLOWED_DEVICES:?HEALTH_SERVER_ALLOWED_DEVICES is required}"
: "${HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN:?HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN is required}"

if [ "${HEALTH_SERVER_ENV:-}" != "dev" ] || \
   [ "${HEALTH_SERVER_ENCRYPTION_MODE:-}" != "plaintext" ] || \
   [ "${HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE:-}" != "true" ]; then
  echo "P6 本地脚本仅允许显式 dev/plaintext 技术预览；生产存储必须继续 fail closed。" >&2
  exit 1
fi

case "$HEALTH_SERVER_ALLOWED_DEVICES:$HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN" in
  *replace-*)
    echo "拒绝使用示例 secret；请在未提交的 .env.p6.local 中替换。" >&2
    exit 1
    ;;
esac

HOST=${HEALTH_SERVER_BIND_HOST:-127.0.0.1}
PORT=${HEALTH_SERVER_PORT:-8787}
export HEALTH_SERVER_BASE_URL=${HEALTH_SERVER_BASE_URL:-"http://127.0.0.1:$PORT"}
export PYTHONPATH="$ROOT/services/health-server${PYTHONPATH:+:$PYTHONPATH}"

echo "启动 P6 Internal Alpha dev/plaintext 技术预览；非 Private Beta，非 production ready。"
python3 -m uvicorn health_server.app:app \
  --host "$HOST" --port "$PORT" --log-level warning &
server_pid=$!

cleanup() {
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

attempt=0
until python3 -c "import urllib.request; urllib.request.urlopen('$HEALTH_SERVER_BASE_URL/healthz', timeout=.2).read()" 2>/dev/null; do
  attempt=$((attempt + 1))
  if ! kill -0 "$server_pid" 2>/dev/null || [ "$attempt" -ge 50 ]; then
    echo "health-server 启动失败。" >&2
    exit 1
  fi
  sleep 0.1
done

node "$ROOT/packages/openclaw-health/bin/openclaw-health-worker.mjs" --poll
