import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

import { pullOnce } from "../lib/events.mjs";
import { SAFETY_GUIDANCE } from "../lib/guard.mjs";
import {
  HEALTH_AGENT_ID,
  HEALTH_MODEL_REF,
  registerOpenClawHealthPlugin,
} from "../lib/plugin.mjs";


const PACKAGE_ROOT = new URL("../", import.meta.url);
const ALLOWED_TOOLS = [
  "health_context_get",
  "health_events_list",
  "health_event_ack",
  "health_report_write",
];


async function readStdin() {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  return JSON.parse(Buffer.concat(chunks).toString("utf8"));
}


async function readJson(relative) {
  return JSON.parse(await readFile(new URL(relative, PACKAGE_ROOT), "utf8"));
}


function parseToolResult(result) {
  assert.deepEqual(result?.content?.map(({ type }) => type), ["text"]);
  return JSON.parse(result.content[0].text);
}


const input = await readStdin();
assert.ok(input.context && typeof input.context === "object");
assert.ok(input.event && typeof input.event === "object");

const manifest = await readJson("openclaw.plugin.json");
const agentFragment = await readJson("agents/health-assistant.openclaw.json");
const healthAgent = agentFragment.agents.list.find(({ id }) => id === HEALTH_AGENT_ID);
const skill = await readFile(
  new URL("skills/local-health-warehouse/SKILL.md", PACKAGE_ROOT),
  "utf8",
);
const workspace = await readFile(new URL("workspace/AGENTS.md", PACKAGE_ROOT), "utf8");

assert.deepEqual(manifest.contracts.tools, ALLOWED_TOOLS);
assert.deepEqual(manifest.skills, ["./skills"]);
assert.deepEqual(
  manifest.toolMetadata,
  Object.fromEntries(ALLOWED_TOOLS.map((name) => [name, { optional: true }])),
);
assert.deepEqual(healthAgent.model, { primary: HEALTH_MODEL_REF, fallbacks: [] });
assert.deepEqual(healthAgent.skills, ["local-health-warehouse"]);
assert.equal(healthAgent.workspace, "~/.openclaw-openhealthagent/workspace-health-assistant");
assert.equal(agentFragment.models.providers.ollama.baseUrl, "http://127.0.0.1:11434");
assert.deepEqual(agentFragment.plugins.allow, ["openclaw-health"]);
assert.equal(healthAgent.sandbox.mode, "all");
assert.equal(healthAgent.sandbox.workspaceAccess, "none");
assert.deepEqual(healthAgent.tools.allow, ALLOWED_TOOLS);
for (const denied of ["exec", "read", "write", "browser", "web_search", "email", "message"]) {
  assert.ok(healthAgent.tools.deny.includes(denied));
}
assert.match(skill, /^---\nname: local-health-warehouse\n/);
assert.match(skill, /不得诊断/);
assert.match(workspace, /local-health-warehouse/);
assert.match(workspace, /默认不向外部模型/);

const audits = [];
const calls = [];
let report;
let ack;
const client = {
  async audit(record) {
    audits.push(record);
    return { status: "accepted" };
  },
  async eventsList() {
    calls.push("events.list");
    return { events: [input.event] };
  },
  async contextGet() {
    calls.push("context.get");
    return input.context;
  },
  async reportWrite(payload) {
    calls.push("report.write");
    report = payload;
    return { report_id: "mock-host-report", status: "written" };
  },
  async eventAck(payload) {
    calls.push("event.ack");
    ack = payload;
    return { event_id: payload.event_id, status: "acked" };
  },
};

const registeredTools = [];
const hooks = [];
registerOpenClawHealthPlugin(
  {
    registerTool(factory, options) {
      registeredTools.push({ factory, options });
    },
    on(name, handler, options) {
      hooks.push({ name, handler, options });
    },
  },
  { clientFactory: () => client },
);

assert.deepEqual(
  registeredTools.map(({ options }) => options),
  ALLOWED_TOOLS.map((name) => ({ name, optional: true })),
);
for (const { factory } of registeredTools) {
  assert.equal(
    factory({ agentId: "main", activeModel: { modelRef: HEALTH_MODEL_REF } }),
    null,
  );
  assert.equal(
    factory({ agentId: HEALTH_AGENT_ID, activeModel: { modelRef: "cloud/model" } }),
    null,
  );
  assert.equal(factory({ agentId: HEALTH_AGENT_ID }), null);
}

const runtimeContext = {
  agentId: HEALTH_AGENT_ID,
  sessionKey: "p4-acceptance-session",
  activeModel: { modelRef: HEALTH_MODEL_REF },
  config: agentFragment,
};
const tools = Object.fromEntries(
  registeredTools.map(({ factory, options }) => {
    const registered = factory(runtimeContext);
    assert.ok(registered, `${options.name} unavailable to dedicated local agent`);
    return [
      options.name,
      async (params) => parseToolResult(await registered.execute(`p4:${options.name}`, params)),
    ];
  }),
);

const results = await pullOnce(tools, {
  requestId: "p4-mock-host-pull",
  progress: new Map(),
});
assert.deepEqual(results.map(({ status }) => status), ["processed"]);
assert.ok(report);
assert.ok(ack);

const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
const beforeAgentStart = hooks.find(({ name }) => name === "before_agent_start");
const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
assert.ok(beforeToolCall, "before_tool_call hook missing");
assert.ok(Number(beforeToolCall.options.priority) > 0);
assert.ok(beforeAgentStart, "before_agent_start hook missing");
assert.ok(outputGate, "reply_payload_sending hook missing");
assert.ok(hooks.some(({ name }) => name === "session_end"), "session_end hook missing");
await beforeAgentStart.handler({}, {
  agentId: HEALTH_AGENT_ID,
  sessionKey: "p4-prompt-only-safety-session",
  runId: "p4-prompt-only-safety-run",
});
const promptOnlySafety = await outputGate.handler({
  kind: "final",
  payload: { text: SAFETY_GUIDANCE },
  sessionKey: "p4-prompt-only-safety-session",
  runId: "p4-prompt-only-safety-run",
});
assert.deepEqual(promptOnlySafety, { payload: { text: SAFETY_GUIDANCE } });
assert.ok(
  audits.some(
    ({ request_id, tool_name, status, result_type, user_visible_action }) =>
      typeof request_id === "string" &&
      request_id.length > 0 &&
      tool_name === "health_response_present" &&
      status === "success" &&
      result_type === "safety_refusal" &&
      user_visible_action === true,
  ),
);
const blocked = await beforeToolCall.handler(
  { toolName: "health.raw.export", params: { request_id: "p4-forbidden" } },
  { agentId: HEALTH_AGENT_ID },
);
assert.equal(blocked.block, true);
assert.match(blocked.blockReason, /不能导出原始数据/);
assert.ok(
  audits.some(
    ({ tool_name, status }) => tool_name === "health.raw.export" && status === "blocked",
  ),
);

process.stdout.write(
  JSON.stringify({
    validation_boundary: "mock-plugin-host",
    optional_tool_count: registeredTools.length,
    forbidden_blocked: blocked.block,
    prompt_only_safety_published: promptOnlySafety.payload.text === SAFETY_GUIDANCE,
    call_order: calls,
    report,
    ack,
    audits,
  }),
);
