import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { createServer } from "node:http";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";
import { after, before, test } from "node:test";


const execFileAsync = promisify(execFile);
let server;
let baseUrl;
let events = [];
let eventResponses = [];
let eventRequestCount = 0;


before(async () => {
  server = createServer((request, response) => {
    response.setHeader("Content-Type", "application/json");
    if (request.method === "GET" && request.url?.startsWith("/api/v1/openclaw/events?")) {
      eventRequestCount += 1;
      const configured = eventResponses.shift();
      if (configured?.status) {
        response.writeHead(configured.status).end(configured.body || "{}");
      } else {
        response.end(JSON.stringify({ events: configured?.events || events }));
      }
      return;
    }
    if (request.method === "POST" && request.url === "/api/v1/openclaw/audit") {
      request.resume();
      response.end('{"status":"accepted"}');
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


function runPoll() {
  return execFileAsync(
    process.execPath,
    [fileURLToPath(new URL("../bin/openclaw-health-worker.mjs", import.meta.url)), "--poll"],
    {
      env: {
        ...process.env,
        HEALTH_SERVER_BASE_URL: baseUrl,
        HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test-token",
        OPENCLAW_HEALTH_POLL_INTERVAL_MS: "1000",
      },
      timeout: 1_500,
    },
  );
}


async function runPollUntilStderr(timeoutMs = 1_500) {
  const child = spawn(
    process.execPath,
    [fileURLToPath(new URL("../bin/openclaw-health-worker.mjs", import.meta.url)), "--poll"],
    {
      env: {
        ...process.env,
        HEALTH_SERVER_BASE_URL: baseUrl,
        HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test-token",
        OPENCLAW_HEALTH_POLL_INTERVAL_MS: "1000",
      },
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  let stderr = "";
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk) => { stderr += chunk; });
  await new Promise((resolve) => {
    const timeout = setTimeout(resolve, timeoutMs);
    child.stderr.once("data", () => {
      clearTimeout(timeout);
      resolve();
    });
  });
  const wasRunning = child.exitCode === null;
  child.kill("SIGTERM");
  await new Promise((resolve) => child.once("exit", resolve));
  return { stderr, wasRunning };
}


test("pull-once exits zero when every event succeeds", async () => {
  eventResponses = [];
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
  eventResponses = [];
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


test("poll reports opaque failed event ids from an interval and keeps running", async () => {
  events = [];
  eventRequestCount = 0;
  eventResponses = [
    { events: [] },
    { events: [{
      event_id: "evt-poll-failed",
      event_type: "health.daily.updated",
      affected_dates: [],
      changed_metrics: ["sensitive-health-payload"],
      created_at: "2026-07-11T00:00:00Z",
    }] },
  ];

  const result = await runPollUntilStderr();

  assert.equal(result.wasRunning, true);
  assert.ok(eventRequestCount >= 2);
  assert.match(result.stderr, /poll failed for event\(s\): evt-poll-failed/);
  assert.doesNotMatch(result.stderr, /sensitive-health-payload/);
});


test("poll reports opaque failed event ids from its initial round and keeps running", async () => {
  events = [];
  eventResponses = [{ events: [{
    event_id: "evt-initial-poll-failed",
    event_type: "health.daily.updated",
    affected_dates: [],
    changed_metrics: ["sensitive-initial-health-payload"],
    created_at: "2026-07-11T00:00:00Z",
  }] }];

  const result = await runPollUntilStderr(750);

  assert.equal(result.wasRunning, true);
  assert.match(result.stderr, /poll failed for event\(s\): evt-initial-poll-failed/);
  assert.doesNotMatch(result.stderr, /sensitive-initial-health-payload/);
});


test("poll exits nonzero when its initial transport request fails", async () => {
  eventResponses = [{ status: 500, body: "sensitive-health-response-body" }];

  await assert.rejects(
    runPoll(),
    (error) => {
      assert.notEqual(error.code, 0);
      assert.match(error.stderr, /health-server request failed with status 500/);
      assert.doesNotMatch(error.stderr, /sensitive-health-response-body/);
      return true;
    },
  );
});


test("poll logs an interval transport failure without leaking its body and keeps running", async () => {
  events = [];
  eventRequestCount = 0;
  eventResponses = [
    { events: [] },
    { status: 500, body: "sensitive-health-response-body" },
  ];

  const result = await runPollUntilStderr();

  assert.equal(result.wasRunning, true);
  assert.ok(eventRequestCount >= 2);
  assert.match(result.stderr, /health-server request failed with status 500/);
  assert.doesNotMatch(result.stderr, /sensitive-health-response-body/);
});
