import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createServer } from "node:http";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { after, before, test } from "node:test";


const execFileAsync = promisify(execFile);
let server;
let baseUrl;
let events = [];


before(async () => {
  server = createServer((request, response) => {
    response.setHeader("Content-Type", "application/json");
    if (request.method === "GET" && request.url?.startsWith("/api/v1/openclaw/events?")) {
      response.end(JSON.stringify({ events }));
      return;
    }
    if (request.method === "POST" && request.url === "/api/v1/openclaw/audit") {
      request.resume();
      response.end("{}");
      return;
    }
    if (request.method === "GET" && request.url?.startsWith("/api/v1/openclaw/context?")) {
      response.end(JSON.stringify({
        context_id: "sha256:test",
        summary_version: "summary_contract_v1",
        period: { days: 7, start_date: "2026-07-05", end_date: "2026-07-11" },
        data_quality: {},
        daily_metrics: [],
        recent_workouts: [],
      }));
      return;
    }
    if (request.method === "POST" && request.url === "/api/v1/openclaw/reports") {
      request.resume();
      response.end('{"report_id":"report-1"}');
      return;
    }
    if (request.method === "POST" && request.url?.endsWith("/ack")) {
      request.resume();
      response.end('{"status":"acked"}');
      return;
    }
    response.writeHead(404).end("{}");
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  baseUrl = `http://127.0.0.1:${address.port}`;
});


after(async () => {
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
});


function runPullOnce() {
  return execFileAsync(
    process.execPath,
    [fileURLToPath(new URL("../bin/openclaw-health-worker.mjs", import.meta.url)), "--pull-once"],
    {
      env: {
        ...process.env,
        HEALTH_SERVER_BASE_URL: baseUrl,
        HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test-token",
      },
    },
  );
}


test("pull-once exits zero when every event succeeds", async () => {
  events = [{
    event_id: "evt-success",
    event_type: "health.daily.updated",
    affected_dates: ["2026-07-11"],
    changed_metrics: ["steps"],
    context_url: "/api/v1/openclaw/context?days=7",
    created_at: "2026-07-11T00:00:00Z",
  }];

  const result = await runPullOnce();

  assert.equal(result.stderr, "");
});


test("pull-once reports failed event results and exits nonzero", async () => {
  events = [{
    event_id: "evt-failed",
    event_type: "health.daily.updated",
    affected_dates: [],
    changed_metrics: [],
    created_at: "2026-07-11T00:00:00Z",
  }];

  await assert.rejects(
    runPullOnce(),
    (error) => {
      assert.notEqual(error.code, 0);
      assert.match(error.stderr, /pull-once failed for event\(s\): evt-failed/);
      return true;
    },
  );
});
