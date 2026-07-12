#!/usr/bin/env node

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { join } from "node:path";
import { spawnSync } from "node:child_process";


const OPENCLAW_VERSION = "2026.6.11";
const OPENCLAW_PROFILE = "openhealthagent";
const PACKAGE_ROOT = fileURLToPath(new URL("../", import.meta.url));
const EXPECTED_TOOLS = [
  "health_context_get",
  "health_events_list",
  "health_event_ack",
  "health_report_write",
];
const temporaryHome = mkdtempSync(join(tmpdir(), "openclaw-health-runtime-"));
const environment = {
  ...process.env,
  HOME: temporaryHome,
  NO_COLOR: "1",
};

function runOpenClaw(args) {
  const result = spawnSync(
    "npx",
    ["-y", `openclaw@${OPENCLAW_VERSION}`, "--profile", OPENCLAW_PROFILE, ...args],
    { encoding: "utf8", env: environment, maxBuffer: 10 * 1024 * 1024 },
  );
  if (result.status !== 0) {
    throw new Error(
      `openclaw ${args.join(" ")} failed\n${result.stdout || ""}${result.stderr || ""}`,
    );
  }
  return result.stdout;
}

try {
  runOpenClaw(["plugins", "install", "--link", PACKAGE_ROOT]);
  const fragment = JSON.parse(
    readFileSync(join(PACKAGE_ROOT, "agents", "health-assistant.openclaw.json"), "utf8"),
  );
  for (const key of ["models", "plugins", "agents"]) {
    runOpenClaw([
      "config",
      "set",
      key,
      JSON.stringify(fragment[key]),
      "--strict-json",
      "--replace",
    ]);
  }
  assert.match(runOpenClaw(["config", "validate"]), /Config valid/);
  const runtime = JSON.parse(
    runOpenClaw(["plugins", "inspect", "openclaw-health", "--runtime", "--json"]),
  );

  assert.equal(runtime.plugin.status, "loaded");
  assert.deepEqual(runtime.plugin.toolNames, EXPECTED_TOOLS);
  assert.deepEqual(runtime.diagnostics, []);
  assert.deepEqual(runtime.typedHooks, [
    { name: "before_agent_start" },
    { name: "before_tool_call", priority: 1_000 },
    { name: "reply_payload_sending", priority: 1_000 },
    { name: "session_end" },
  ]);
  assert.deepEqual(
    runtime.tools,
    EXPECTED_TOOLS.map((name) => ({ names: [name], optional: true })),
  );
  console.log(
    `OpenClaw ${OPENCLAW_VERSION} isolated-profile runtime validation passed.`,
  );
} finally {
  rmSync(temporaryHome, { recursive: true, force: true });
}
