#!/usr/bin/env node

import { createServer } from "node:http";

import { clientFromEnv } from "../lib/client.mjs";
import { pullOnce } from "../lib/events.mjs";
import { createHealthTools } from "../lib/tools.mjs";
import { handleWebhookPayload, validateEvent } from "../lib/webhook.mjs";


const client = clientFromEnv();
const tools = createHealthTools(client);
const mode = process.argv[2] || "--pull-once";
const railway = process.env.HEALTH_SERVER_TRANSPORT_PROFILE === "railway-private";
if (railway && mode !== "--poll" && mode !== "--pull-once") throw new Error("invalid private worker mode");

function failedEventMessage(results, operation) {
  const failedEventIds = results
    .filter(({ status }) => status === "failed")
    .map(({ event_id }) => event_id);
  return failedEventIds.length
    ? `${operation} failed for event(s): ${failedEventIds.join(", ")}`
    : undefined;
}

if (mode === "--pull-once") {
  const results = await pullOnce(tools);
  const failure = failedEventMessage(results, "pull-once");
  if (failure) throw new Error(failure);
} else if (mode === "--poll") {
  const intervalMs = Number(process.env.OPENCLAW_HEALTH_POLL_INTERVAL_MS || 30_000);
  if (!Number.isFinite(intervalMs) || intervalMs < 1_000) throw new Error("poll interval must be at least 1000 ms");
  let stopping = false;
  let timer;
  let wake;
  function stop() {
    stopping = true;
    clearTimeout(timer);
    wake?.();
  }
  if (railway) process.once("SIGTERM", stop);
  let first = true;
  let delayMs = intervalMs;
  while (!stopping) {
    try {
      const failure = failedEventMessage(await pullOnce(tools, { shouldStop: () => stopping }), "poll");
      if (failure) console.error(railway ? "event processing failed" : failure);
      delayMs = intervalMs;
    } catch (error) {
      if (!railway && first) throw error;
      console.error(railway ? "private service unavailable" : error.message);
      if (railway) delayMs = Math.min(delayMs * 2, 60_000);
    }
    first = false;
    if (!stopping) await new Promise(resolve => {
      wake = resolve;
      timer = setTimeout(resolve, delayMs);
    });
  }
} else if (mode === "--webhook") {
  const port = Number(process.env.OPENCLAW_HEALTH_WEBHOOK_PORT || 8788);
  const webhookToken = process.env.OPENCLAW_HEALTH_WEBHOOK_TOKEN;
  if (!webhookToken) throw new Error("OPENCLAW_HEALTH_WEBHOOK_TOKEN is required");
  createServer(async (request, response) => {
    if (request.method !== "POST" || request.url !== "/webhook") {
      response.writeHead(404).end();
      return;
    }
    if (request.headers["x-openclaw-webhook-token"] !== webhookToken) {
      response.writeHead(401).end();
      return;
    }
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    let payload;
    try {
      payload = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      validateEvent(payload);
    } catch {
      response.writeHead(400, { "Content-Type": "application/json" }).end('{"error":"invalid-event"}');
      return;
    }
    try {
      await handleWebhookPayload(payload, tools);
      response.writeHead(202, { "Content-Type": "application/json" }).end('{"status":"accepted"}');
    } catch {
      console.error("webhook processing failed");
      response.writeHead(503, { "Content-Type": "application/json" }).end('{"error":"processing-failed"}');
    }
  }).listen(port, "127.0.0.1");
} else {
  throw new Error("usage: openclaw-health-worker --pull-once|--poll|--webhook");
}
