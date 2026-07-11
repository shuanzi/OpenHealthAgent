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
let reportResponses = [];
let ackRequestCount = 0;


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
      const configured = reportResponses.shift();
      if (configured?.status) {
        response.writeHead(configured.status).end(configured.body || "{}");
      } else {
        response.end('{"report_id":"report-1","status":"written"}');
      }
      return;
    }
    if (request.method === "POST" && request.url?.endsWith("/ack")) {
      ackRequestCount += 1;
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


async function startWebhookWorker() {
  const portProbe = createServer();
  await new Promise((resolve) => portProbe.listen(0, "127.0.0.1", resolve));
  const { port } = portProbe.address();
  await new Promise((resolve, reject) => portProbe.close((error) => error ? reject(error) : resolve()));
  const child = spawn(
    process.execPath,
    [fileURLToPath(new URL("../bin/openclaw-health-worker.mjs", import.meta.url)), "--webhook"],
    {
      env: {
        ...process.env,
        HEALTH_SERVER_BASE_URL: baseUrl,
        HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test-token",
        OPENCLAW_HEALTH_WEBHOOK_PORT: String(port),
        OPENCLAW_HEALTH_WEBHOOK_TOKEN: "webhook-token",
      },
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  let stderr = "";
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk) => { stderr += chunk; });
  const url = `http://127.0.0.1:${port}/webhook`;
  for (let attempt = 0; attempt < 50; attempt += 1) {
    try {
      const response = await fetch(url, {
        method: "POST",
        headers: { "X-OpenClaw-Webhook-Token": "wrong-token" },
      });
      if (response.status === 401) return { child, url, stderr: () => stderr };
    } catch {
      // The loopback listener is still starting.
    }
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  child.kill("SIGTERM");
  throw new Error("webhook worker did not start");
}


async function stopWebhookWorker(worker) {
  if (worker.child.exitCode === null) worker.child.kill("SIGTERM");
  if (worker.child.exitCode === null) {
    await new Promise((resolve) => worker.child.once("exit", resolve));
  }
}


function validWebhookEvent(eventId = "evt-webhook") {
  return {
    event_id: eventId,
    event_type: "health.daily.updated",
    affected_dates: ["2026-07-11"],
    changed_metrics: ["steps"],
    context_url: "/api/v1/openclaw/context?days=7",
    created_at: "2026-07-11T00:00:00Z",
  };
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


test("poll waits for a slow pull to complete before scheduling the next pull", async () => {
  let activeRequests = 0;
  let maxConcurrentRequests = 0;
  let requestCount = 0;
  const slowServer = createServer((request, response) => {
    if (request.method === "POST" && request.url === "/api/v1/openclaw/audit") {
      request.resume();
      response.setHeader("Content-Type", "application/json");
      response.end('{"status":"accepted"}');
      return;
    }
    if (request.method !== "GET" || !request.url?.startsWith("/api/v1/openclaw/events?")) {
      response.writeHead(404).end("{}");
      return;
    }
    requestCount += 1;
    activeRequests += 1;
    maxConcurrentRequests = Math.max(maxConcurrentRequests, activeRequests);
    setTimeout(() => {
      activeRequests -= 1;
      response.setHeader("Content-Type", "application/json");
      response.end('{"events":[]}');
    }, 1_200);
  });
  await new Promise((resolve) => slowServer.listen(0, "127.0.0.1", resolve));
  const address = slowServer.address();
  const child = spawn(
    process.execPath,
    [fileURLToPath(new URL("../bin/openclaw-health-worker.mjs", import.meta.url)), "--poll"],
    {
      env: {
        ...process.env,
        HEALTH_SERVER_BASE_URL: `http://127.0.0.1:${address.port}`,
        HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test-token",
        OPENCLAW_HEALTH_POLL_INTERVAL_MS: "1000",
      },
      stdio: ["ignore", "pipe", "pipe"],
    },
  );

  await new Promise((resolve) => setTimeout(resolve, 3_500));
  const wasRunning = child.exitCode === null;
  if (wasRunning) child.kill("SIGTERM");
  if (child.exitCode === null) {
    await new Promise((resolve) => child.once("exit", resolve));
  }
  await new Promise((resolve, reject) => slowServer.close((error) => error ? reject(error) : resolve()));

  assert.equal(wasRunning, true);
  assert.ok(requestCount >= 2);
  assert.equal(maxConcurrentRequests, 1);
});


test("webhook returns 202 after processing and acknowledging a valid event", async () => {
  reportResponses = [];
  ackRequestCount = 0;
  const worker = await startWebhookWorker();
  try {
    const response = await fetch(worker.url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-OpenClaw-Webhook-Token": "webhook-token",
      },
      body: JSON.stringify(validWebhookEvent("evt-webhook-success")),
    });

    assert.equal(response.status, 202);
    assert.deepEqual(await response.json(), { status: "accepted" });
    assert.equal(ackRequestCount, 1);
  } finally {
    await stopWebhookWorker(worker);
  }
});


test("webhook returns invalid-event for malformed JSON", async () => {
  const worker = await startWebhookWorker();
  try {
    const response = await fetch(worker.url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-OpenClaw-Webhook-Token": "webhook-token",
      },
      body: "{broken",
    });

    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid-event" });
  } finally {
    await stopWebhookWorker(worker);
  }
});


test("webhook returns invalid-event for valid JSON rejected by event validation", async () => {
  const worker = await startWebhookWorker();
  try {
    const invalidEvent = validWebhookEvent("evt-webhook-invalid-structure");
    delete invalidEvent.context_url;
    const response = await fetch(worker.url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-OpenClaw-Webhook-Token": "webhook-token",
      },
      body: JSON.stringify(invalidEvent),
    });

    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid-event" });
  } finally {
    await stopWebhookWorker(worker);
  }
});


test("webhook returns processing-failed without acknowledging or leaking downstream data", async () => {
  reportResponses = [{ status: 500, body: "sensitive-health-response-body" }];
  ackRequestCount = 0;
  const worker = await startWebhookWorker();
  try {
    const event = validWebhookEvent("evt-webhook-downstream-failed");
    event.changed_metrics = ["sensitive-health-payload"];
    const response = await fetch(worker.url, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-OpenClaw-Webhook-Token": "webhook-token",
      },
      body: JSON.stringify(event),
    });
    const responseText = await response.text();

    assert.equal(response.status, 503);
    assert.equal(responseText, '{"error":"processing-failed"}');
    assert.equal(ackRequestCount, 0);
    assert.match(worker.stderr(), /webhook processing failed/);
    for (const forbidden of ["sensitive-health-response-body", "sensitive-health-payload"]) {
      assert.doesNotMatch(responseText, new RegExp(forbidden));
      assert.doesNotMatch(worker.stderr(), new RegExp(forbidden));
    }
  } finally {
    await stopWebhookWorker(worker);
  }
});
