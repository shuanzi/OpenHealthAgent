FROM node:24-bookworm-slim@sha256:55fb5f5a527ea2c5c4a95f963e48ef90aa38c7b346054fdc8ee9957a2b55d205
WORKDIR /app
COPY packages/openclaw-health/lib /app/lib
COPY packages/openclaw-health/bin/openclaw-health-worker.mjs /app/bin/openclaw-health-worker.mjs
USER 10001:10001
CMD ["node", "/app/bin/openclaw-health-worker.mjs", "--poll"]
