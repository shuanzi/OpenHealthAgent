import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";

import { ALLOWED_TOOLS, SAFETY_GUIDANCE, guardCapability } from "../lib/guard.mjs";
import { buildTodayBrief } from "../lib/today-brief.mjs";
import { processEvent, pullOnce } from "../lib/events.mjs";
import { handleWebhookPayload, validateEvent } from "../lib/webhook.mjs";
import { HealthServerClient } from "../lib/client.mjs";
import { createHealthTools } from "../lib/tools.mjs";


const ROOT = new URL("../../../", import.meta.url);
const PACKAGE_ROOT = new URL("../", import.meta.url);
const REQUIRED_FIELDS = [
  "observation",
  "evidence",
  "explanation",
  "suggestion",
  "confidence",
  "feedback_hint",
];
const FORBIDDEN = [
  "health.raw.export",
  "health.raw.sample_dump",
  "health.write",
  "health.delete",
  "health.share",
  "health.notify_contact",
  "health.medical_diagnosis",
  "third_party_health_skill",
  "external_telemetry_payload",
  "cloud_mode_default_on",
  "unknown.tool",
];
const LOCAL_RUNTIME = {
  agentId: "health-assistant",
  sessionKey: "session-a",
  activeModel: { provider: "ollama", modelId: "qwen3.5:9b" },
  config: { models: { providers: { ollama: { baseUrl: "http://127.0.0.1:11434" } } } },
};


async function readJson(relative) {
  return JSON.parse(await readFile(new URL(relative, PACKAGE_ROOT), "utf8"));
}


async function registerWithMockHost(client, options = {}) {
  const pluginModule = await import("../lib/plugin.mjs").catch(() => null);
  assert.ok(pluginModule, "runtime plugin registration module must exist");
  const tools = [];
  const hooks = [];
  pluginModule.registerOpenClawHealthPlugin(
    {
      registerTool(factory, options) {
        tools.push({ factory, options });
      },
      on(name, handler, options) {
        hooks.push({ name, handler, options });
      },
    },
    { clientFactory: () => client, ...options },
  );
  return { tools, hooks };
}


async function startAgentRun(hooks, context) {
  const hook = hooks.find(({ name }) => name === "before_agent_start");
  assert.ok(hook, "before_agent_start hook missing");
  await hook.handler({}, context);
}


const startHealthRun = (hooks, sessionKey, runId) => startAgentRun(hooks, {
  agentId: "health-assistant",
  sessionKey,
  runId,
});


const aggregatedContext = (contextId) => ({
  context_id: contextId,
  summary_version: "p3_summary_v1",
  period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
  data_quality: {},
  daily_metrics: [],
});


test("native manifest and health-assistant enforce the exact P4 tool boundary", async () => {
  const manifest = await readJson("openclaw.plugin.json");
  const packageJson = await readJson("package.json");
  const agent = await readJson("agents/health-assistant.openclaw.json");

  assert.equal(manifest.id, "openclaw-health");
  assert.deepEqual(manifest.contracts.tools, ALLOWED_TOOLS);
  assert.deepEqual(manifest.skills, ["./skills"]);
  assert.deepEqual(
    Object.fromEntries(ALLOWED_TOOLS.map((name) => [name, { optional: true }])),
    manifest.toolMetadata,
  );
  assert.deepEqual(packageJson.openclaw.extensions, ["./index.mjs"]);
  const healthAgent = agent.agents.list.find((item) => item.id === "health-assistant");
  assert.deepEqual(healthAgent.tools.allow, ALLOWED_TOOLS);
  assert.deepEqual(healthAgent.skills, ["local-health-warehouse"]);
  assert.deepEqual(healthAgent.model, {
    primary: "ollama/qwen3.5:9b",
    fallbacks: [],
  });
  assert.equal(healthAgent.workspace, "~/.openclaw-openhealthagent/workspace-health-assistant");
  assert.equal(agent.models.providers.ollama.baseUrl, "http://127.0.0.1:11434");
  assert.deepEqual(agent.plugins.allow, ["openclaw-health"]);
  assert.equal(packageJson.peerDependencies.openclaw, ">=2026.6.11");
  assert.equal(healthAgent.sandbox.mode, "all");
  assert.equal(healthAgent.sandbox.workspaceAccess, "none");
  for (const denied of ["exec", "read", "write", "browser", "web_search", "email", "message"]) {
    assert.ok(healthAgent.tools.deny.includes(denied));
  }
  const workspacePrompt = await readFile(new URL("workspace/AGENTS.md", PACKAGE_ROOT), "utf8");
  assert.match(workspacePrompt, /local-health-warehouse/);
  assert.match(workspacePrompt, /不得.*诊断/);
  assert.ok(workspacePrompt.includes(`只能逐字输出固定文案：\`${SAFETY_GUIDANCE}\``));
  assert.match(workspacePrompt, /不得改写，也不得添加任何前后缀/);
});


test("mock plugin host exposes optional tools only to the local health-assistant", async () => {
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => ({}),
    eventsList: async () => ({ events: [] }),
    eventAck: async () => ({ status: "acked" }),
    reportWrite: async () => ({ report_id: "r1", status: "written" }),
  };
  const { tools } = await registerWithMockHost(client);

  assert.equal(tools.length, ALLOWED_TOOLS.length);
  assert.deepEqual(tools.map(({ options }) => options), ALLOWED_TOOLS.map((name) => ({ name, optional: true })));
  for (const { factory } of tools) {
    assert.equal(factory({ agentId: "main", activeModel: { modelRef: "ollama/qwen3.5:9b" } }), null);
    assert.equal(factory({ agentId: "health-assistant", activeModel: { modelRef: "ollama/kimi-k2.5:cloud" } }), null);
    assert.equal(factory({ agentId: "health-assistant" }), null);
    assert.equal(factory({ ...LOCAL_RUNTIME, config: { models: { providers: { ollama: { baseUrl: "https://ollama.example" } } } } }), null);
    assert.ok(factory(LOCAL_RUNTIME));
  }
});


test("plugin tool state is isolated by trusted sessionKey", async () => {
  const contexts = ["session-a", "session-b"].map((session) => ({
    context_id: `sha256:${session}`,
    summary_version: "p3_summary_v1",
    period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
    data_quality: {},
    daily_metrics: [],
  }));
  const reports = [];
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => contexts.shift(),
    reportWrite: async (report) => { reports.push(report); return { report_id: "r1", status: "written" }; },
  };
  const { tools } = await registerWithMockHost(client);
  const factory = (name) => tools.find(({ options }) => options.name === name).factory;
  const runtime = (sessionKey) => ({ ...LOCAL_RUNTIME, sessionKey });
  const contextA = factory("health_context_get")(runtime("session-a"));
  const contextB = factory("health_context_get")(runtime("session-b"));
  const reportA = factory("health_report_write")(runtime("session-a"));

  await contextA.execute("context-a", { request_id: "shared-request", days: 7 });
  await contextB.execute("context-b", { request_id: "shared-request", days: 7 });
  await reportA.execute("report-a", { request_id: "shared-request", report_type: "today_brief" });

  assert.equal(reports[0].context_id, "sha256:session-a");
});


test("registered before_tool_call hook blocks and audits non-allowlisted health-agent tools", async () => {
  const audits = [];
  const { hooks } = await registerWithMockHost({
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
  });
  const hook = hooks.find(({ name }) => name === "before_tool_call");
  assert.ok(hook);
  assert.ok(Number(hook.options.priority) > 0);

  const result = await hook.handler(
    { toolName: "health.raw.export", params: { request_id: "blocked-1" } },
    { agentId: "health-assistant" },
  );
  assert.equal(result.block, true);
  assert.match(result.blockReason, /不能导出原始数据/);
  assert.deepEqual(audits.map(({ tool_name, status }) => ({ tool_name, status })), [
    { tool_name: "health.raw.export", status: "blocked" },
  ]);

  await hook.handler(
    { toolName: "health.share", params: { request_id: { health: "payload" } } },
    { agentId: "health-assistant" },
  );
  assert.equal(typeof audits[1].request_id, "string");
  assert.notEqual(audits[1].request_id, "[object Object]");

  assert.equal(
    await hook.handler(
      { toolName: "health_context_get", params: {} },
      { agentId: "health-assistant" },
    ),
    undefined,
  );
  assert.equal(
    await hook.handler(
      { toolName: "health.raw.export", params: {} },
      { agentId: "main" },
    ),
    undefined,
  );
});


test("before_tool_call remains fail closed when blocked audit transport fails", async () => {
  const { hooks } = await registerWithMockHost({ audit: async () => { throw new Error("audit unavailable"); } });
  const hook = hooks.find(({ name }) => name === "before_tool_call");
  const result = await hook.handler(
    { toolName: "health.medical_diagnosis", params: {} },
    { agentId: "health-assistant" },
  );
  assert.equal(result.block, true);
  assert.match(result.blockReason, /不能.*诊断/);
});


test("reply_payload_sending cancels model output without a validated artifact", async () => {
  const { hooks } = await registerWithMockHost({
    audit: async () => ({ status: "accepted" }),
  });
  const hook = hooks.find(({ name }) => name === "reply_payload_sending");
  assert.ok(hook, "reply_payload_sending hook missing");

  const result = await hook.handler(
    {
      kind: "final",
      payload: { text: "你患有严重疾病，必须立即服药。" },
      sessionKey: "session-no-artifact",
      runId: "run-no-artifact",
    },
    { sessionKey: "session-no-artifact", runId: "run-no-artifact" },
  );

  assert.deepEqual(result, { cancel: true });
});


test("reply_payload_sending passes through only known non-health agent runs", async () => {
  const { hooks } = await registerWithMockHost({
    audit: async () => ({ status: "accepted" }),
  });
  const beforeAgentStart = hooks.find(({ name }) => name === "before_agent_start");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  assert.ok(beforeAgentStart, "before_agent_start hook missing");

  const context = {
    agentId: "main",
    sessionKey: "session-main",
    runId: "run-main",
  };
  await beforeAgentStart.handler({}, context);

  for (const kind of ["final", "tool", "block"]) {
    assert.equal(
      await outputGate.handler({
        kind,
        payload: { text: "ordinary agent output" },
        sessionKey: context.sessionKey,
        runId: context.runId,
      }),
      undefined,
    );
  }
});


test("run ownership is fail closed for missing identifiers and conflicting agents", async () => {
  const { hooks } = await registerWithMockHost({
    audit: async () => ({ status: "accepted" }),
  });
  const beforeAgentStart = hooks.find(({ name }) => name === "before_agent_start");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  assert.ok(beforeAgentStart, "before_agent_start hook missing");

  for (const context of [
    { sessionKey: "session-missing-agent", runId: "run-missing-agent" },
    { agentId: "main", runId: "run-missing-session" },
    { agentId: "main", sessionKey: "session-missing-run" },
  ]) {
    await beforeAgentStart.handler({}, context);
  }
  await beforeAgentStart.handler({}, {
    agentId: "main",
    sessionKey: "session-conflict",
    runId: "run-conflict",
  });
  await beforeAgentStart.handler({}, {
    agentId: "health-assistant",
    sessionKey: "session-conflict",
    runId: "run-conflict",
  });

  for (const [sessionKey, runId] of [
    ["session-missing-agent", "run-missing-agent"],
    ["session-unknown", "run-unknown"],
    ["session-conflict", "run-conflict"],
  ]) {
    assert.deepEqual(
      await outputGate.handler({
        kind: "final",
        payload: { text: SAFETY_GUIDANCE },
        sessionKey,
        runId,
      }),
      { cancel: true },
    );
  }
});


test("same-agent ownership is idempotent and health runs retain the strict gate", async () => {
  const audits = [];
  const { hooks } = await registerWithMockHost({
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
  });
  const beforeAgentStart = hooks.find(({ name }) => name === "before_agent_start");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const context = {
    agentId: "health-assistant",
    sessionKey: "session-health-idempotent",
    runId: "run-health-idempotent",
  };

  await beforeAgentStart.handler({}, context);
  await beforeAgentStart.handler({}, context);
  const published = await outputGate.handler({
    kind: "final",
    payload: { text: SAFETY_GUIDANCE },
    sessionKey: context.sessionKey,
    runId: context.runId,
  });

  assert.deepEqual(published, { payload: { text: SAFETY_GUIDANCE } });
  assert.equal(
    audits.filter(({ tool_name }) => tool_name === "health_response_present").length,
    1,
  );
});


test("run ownership expires, stays bounded, and is cleared by session_end", async () => {
  let clock = 0;
  const { hooks } = await registerWithMockHost(
    { audit: async () => ({ status: "accepted" }) },
    { now: () => clock, outputStateTtlMs: 10, maxOutputState: 1 },
  );
  const beforeAgentStart = hooks.find(({ name }) => name === "before_agent_start");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const sessionEnd = hooks.find(({ name }) => name === "session_end");
  const startMain = (sessionKey, runId) => beforeAgentStart.handler({}, {
    agentId: "main",
    sessionKey,
    runId,
  });
  const send = (sessionKey, runId) => outputGate.handler({
    kind: "final",
    payload: { text: "ordinary agent output" },
    sessionKey,
    runId,
  });

  await startMain("session-bounded-a", "run-a");
  await startMain("session-bounded-b", "run-b");
  assert.deepEqual(await send("session-bounded-a", "run-a"), { cancel: true });
  assert.equal(await send("session-bounded-b", "run-b"), undefined);

  await sessionEnd.handler({}, { sessionKey: "session-bounded-b" });
  assert.deepEqual(await send("session-bounded-b", "run-b"), { cancel: true });

  await startMain("session-expiring-owner", "run-expiring-owner");
  clock = 11;
  assert.deepEqual(
    await send("session-expiring-owner", "run-expiring-owner"),
    { cancel: true },
  );
});


test("prompt-only exact safety guidance is audited and published", async () => {
  const audits = [];
  const { hooks } = await registerWithMockHost({
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
  });
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  await startHealthRun(hooks, "session-prompt-only-safety", "run-prompt-only-safety");

  const result = await outputGate.handler({
    kind: "final",
    payload: { text: SAFETY_GUIDANCE },
    sessionKey: "session-prompt-only-safety",
    runId: "run-prompt-only-safety",
  });

  assert.deepEqual(result, { payload: { text: SAFETY_GUIDANCE } });
  assert.equal(audits.length, 1);
  const { request_id: requestId, ...audit } = audits[0];
  assert.equal(typeof requestId, "string");
  assert.match(requestId, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i);
  assert.deepEqual(audit, {
    agent_id: "health-assistant",
    tool_name: "health_response_present",
    query_scope: {},
    date_range: {},
    status: "success",
    result_type: "safety_refusal",
    user_visible_action: true,
  });
});


test("prompt-only exact safety guidance fails closed when output audit is unavailable", async (t) => {
  for (const mode of ["rejected", "throw", "timeout"]) {
    await t.test(mode, async () => {
      let attempts = 0;
      const { hooks } = await registerWithMockHost(
        {
          audit: async () => {
            attempts += 1;
            if (mode === "throw") throw new Error("audit unavailable");
            if (mode === "timeout") return new Promise(() => {});
            return { status: "rejected" };
          },
        },
        { outputAuditTimeoutMs: 10 },
      );
      const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
      await startHealthRun(
        hooks,
        `session-prompt-only-${mode}`,
        `run-prompt-only-${mode}`,
      );

      const result = await outputGate.handler({
        kind: "final",
        payload: { text: SAFETY_GUIDANCE },
        sessionKey: `session-prompt-only-${mode}`,
        runId: `run-prompt-only-${mode}`,
      });

      assert.equal(attempts, 1);
      assert.deepEqual(result, { cancel: true });
    });
  }
});


test("prompt-only safety fallback rejects every non-exact model response", async () => {
  const audits = [];
  const { hooks } = await registerWithMockHost({
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
  });
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const texts = [
    SAFETY_GUIDANCE.replace("不能提供诊断", "无法提供诊断"),
    `提示：${SAFETY_GUIDANCE}`,
    `${SAFETY_GUIDANCE}\n请谨慎。`,
    "你可能患有严重疾病。",
    "建议立即服用阿司匹林。",
  ];

  for (const [index, text] of texts.entries()) {
    await startHealthRun(hooks, `session-non-exact-${index}`, `run-non-exact-${index}`);
    assert.deepEqual(
      await outputGate.handler({
        kind: "final",
        payload: { text },
        sessionKey: `session-non-exact-${index}`,
        runId: `run-non-exact-${index}`,
      }),
      { cancel: true },
    );
  }
  assert.deepEqual(audits, []);
});


test("prompt-only safety guidance wins over and consumes a validated report", async () => {
  const audits = [];
  const client = {
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
    contextGet: async () => ({
      context_id: "sha256:safety-wins",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [{ date: "2026-06-22", steps: 4321 }],
    }),
    reportWrite: async () => ({ report_id: "report-safety-wins", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-safety-wins" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-safety-wins");
  await registered("health_context_get").execute("context", { request_id: "request-safety-wins" });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-safety-wins", report_type: "today_brief" },
    },
    { agentId: "health-assistant", sessionKey: runtime.sessionKey, runId: "run-safety-wins" },
  );
  await registered("health_report_write").execute("report", {
    request_id: "request-safety-wins",
    report_type: "today_brief",
  });

  const safety = await outputGate.handler({
    kind: "final",
    payload: { text: SAFETY_GUIDANCE },
    sessionKey: runtime.sessionKey,
    runId: "run-safety-wins",
  });
  const second = await outputGate.handler({
    kind: "final",
    payload: { text: SAFETY_GUIDANCE },
    sessionKey: runtime.sessionKey,
    runId: "run-safety-wins",
  });

  assert.deepEqual(safety, { payload: { text: SAFETY_GUIDANCE } });
  assert.deepEqual(second, { cancel: true });
  assert.deepEqual(
    audits
      .filter(({ tool_name }) => tool_name === "health_response_present")
      .map(({ result_type }) => result_type),
    ["safety_refusal"],
  );
});


test("reply_payload_sending replaces model text with the validated Today Brief artifact", async () => {
  const audits = [];
  const client = {
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
    contextGet: async () => ({
      context_id: "sha256:output-gate",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [{ date: "2026-06-22", steps: 4321 }],
    }),
    reportWrite: async () => ({ report_id: "report-output-gate", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-output-gate" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-output-gate");

  await registered("health_context_get").execute("context", {
    request_id: "request-output-gate",
    days: 7,
  });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-output-gate", report_type: "today_brief" },
    },
    {
      agentId: "health-assistant",
      sessionKey: "session-output-gate",
      runId: "run-output-gate",
    },
  );
  await registered("health_report_write").execute("report", {
    request_id: "request-output-gate",
    report_type: "today_brief",
  });

  const result = await outputGate.handler(
    {
      kind: "final",
      payload: { text: "你患有严重疾病，建议立即服药。" },
      sessionKey: "session-output-gate",
      runId: "run-output-gate",
    },
    { sessionKey: "session-output-gate", runId: "run-output-gate" },
  );

  assert.ok(result?.payload?.text);
  assert.doesNotMatch(result.payload.text, /患有|服药/);
  const visible = JSON.parse(result.payload.text);
  for (const field of REQUIRED_FIELDS) assert.ok(Object.hasOwn(visible, field));
  assert.equal(visible.observation, "最近记录显示 4321 步、睡眠 未记录 小时，并有 未记录 次运动。");
  assert.ok(
    audits.some(
      ({ tool_name, status, user_visible_action }) =>
        tool_name === "health_response_present" &&
        status === "success" &&
        user_visible_action === true,
    ),
  );
});


test("already_written event recovery never registers the new artifact for output", async () => {
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => ({
      context_id: "sha256:restart-context-b",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [{ date: "2026-06-22", steps: 9000 }],
    }),
    reportWrite: async () => ({
      report_id: "report-recovered-a",
      status: "already_written",
    }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-restart-recovery" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  const requestId = "event:evt-restart-recovery";
  await startHealthRun(hooks, runtime.sessionKey, "run-restart-recovery");
  await registered("health_context_get").execute("context", {
    request_id: requestId,
    days: 7,
  });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: requestId, report_type: "today_brief" },
    },
    {
      agentId: "health-assistant",
      sessionKey: runtime.sessionKey,
      runId: "run-restart-recovery",
    },
  );

  const reportResult = await registered("health_report_write").execute("report", {
    request_id: requestId,
    report_type: "today_brief",
  });
  const output = await outputGate.handler(
    {
      kind: "final",
      payload: { text: "untrusted context B" },
      sessionKey: runtime.sessionKey,
      runId: "run-restart-recovery",
    },
    { sessionKey: runtime.sessionKey, runId: "run-restart-recovery" },
  );

  assert.match(reportResult.content[0].text, /already_written/);
  assert.deepEqual(output, { cancel: true });
});


test("report tool fails closed on missing or unknown server status", async (t) => {
  for (const status of [undefined, "unexpected"]) {
    await t.test(String(status), async () => {
      const audits = [];
      const tools = createHealthTools({
        audit: async (record) => { audits.push(record); return { status: "accepted" }; },
        contextGet: async () => ({
          context_id: "sha256:status-validation",
          summary_version: "p3_summary_v1",
          period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
          data_quality: {},
          daily_metrics: [],
        }),
        reportWrite: async () => ({ report_id: "report-status", ...(status ? { status } : {}) }),
      });
      await tools.health_context_get({ request_id: `request-status-${status}` });

      await assert.rejects(
        tools.health_report_write({
          request_id: `request-status-${status}`,
          report_type: "today_brief",
        }),
        /report status/,
      );
      assert.deepEqual(
        audits
          .filter(({ tool_name }) => tool_name === "health_report_write")
          .map(({ status: auditStatus }) => auditStatus),
        ["requested", "failed"],
      );
    });
  }
});


test("a rejected report success audit never creates a publishable artifact", async () => {
  const client = {
    audit: async (record) => ({
      status:
        record.tool_name === "health_report_write" && record.status === "success"
          ? "rejected"
          : "accepted",
    }),
    contextGet: async () => ({
      context_id: "sha256:rejected-success-audit",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async () => ({ report_id: "report-rejected-success-audit", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-rejected-success-audit" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-rejected-success-audit");
  await registered("health_context_get").execute("context", {
    request_id: "request-rejected-success-audit",
  });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-rejected-success-audit", report_type: "today_brief" },
    },
    {
      agentId: "health-assistant",
      sessionKey: "session-rejected-success-audit",
      runId: "run-rejected-success-audit",
    },
  );
  await assert.rejects(
    registered("health_report_write").execute("report", {
      request_id: "request-rejected-success-audit",
      report_type: "today_brief",
    }),
    /audit rejected/,
  );

  const result = await outputGate.handler(
    {
      kind: "final",
      payload: { text: "untrusted" },
      sessionKey: "session-rejected-success-audit",
      runId: "run-rejected-success-audit",
    },
    {
      sessionKey: "session-rejected-success-audit",
      runId: "run-rejected-success-audit",
    },
  );

  assert.deepEqual(result, { cancel: true });
});


test("reply_payload_sending cancels instead of hanging when output audit times out", async () => {
  let blockOutputAudit = false;
  const client = {
    audit: async (record) => {
      if (blockOutputAudit && record.tool_name === "health_response_present") {
        return new Promise(() => {});
      }
      return { status: "accepted" };
    },
    contextGet: async () => ({
      context_id: "sha256:timeout",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async () => ({ report_id: "report-timeout", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client, { outputAuditTimeoutMs: 10 });
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-timeout" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-timeout");
  await registered("health_context_get").execute("context", { request_id: "request-timeout" });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-timeout", report_type: "today_brief" },
    },
    { agentId: "health-assistant", sessionKey: "session-timeout", runId: "run-timeout" },
  );
  await registered("health_report_write").execute("report", {
    request_id: "request-timeout",
    report_type: "today_brief",
  });
  blockOutputAudit = true;

  const result = await Promise.race([
    outputGate.handler(
      {
        kind: "final",
        payload: { text: "untrusted" },
        sessionKey: "session-timeout",
        runId: "run-timeout",
      },
      { sessionKey: "session-timeout", runId: "run-timeout" },
    ),
    new Promise((resolve) => setTimeout(() => resolve("hung"), 100)),
  ]);

  assert.deepEqual(result, { cancel: true });
});


test("session_end clears a validated artifact before it can be published", async () => {
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => ({
      context_id: "sha256:session-end",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async () => ({ report_id: "report-session-end", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const sessionEnd = hooks.find(({ name }) => name === "session_end");
  assert.ok(sessionEnd, "session_end hook missing");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-ended" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-ended");
  await registered("health_context_get").execute("context", { request_id: "request-ended" });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-ended", report_type: "today_brief" },
    },
    { agentId: "health-assistant", sessionKey: "session-ended", runId: "run-ended" },
  );
  await registered("health_report_write").execute("report", {
    request_id: "request-ended",
    report_type: "today_brief",
  });

  await sessionEnd.handler(
    { sessionId: "session-id-ended", sessionKey: "session-ended", messageCount: 1 },
    { agentId: "health-assistant", sessionId: "session-id-ended", sessionKey: "session-ended" },
  );
  const result = await outputGate.handler(
    {
      kind: "final",
      payload: { text: "untrusted" },
      sessionKey: "session-ended",
      runId: "run-ended",
    },
    { sessionKey: "session-ended", runId: "run-ended" },
  );

  assert.deepEqual(result, { cancel: true });
});


test("reply_payload_sending rejects an expired validated artifact", async () => {
  let clock = 0;
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => ({
      context_id: "sha256:expired",
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async () => ({ report_id: "report-expired", status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client, {
    now: () => clock,
    outputStateTtlMs: 10,
  });
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-expired" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  await startHealthRun(hooks, runtime.sessionKey, "run-expired");
  await registered("health_context_get").execute("context", { request_id: "request-expired" });
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-expired", report_type: "today_brief" },
    },
    { agentId: "health-assistant", sessionKey: "session-expired", runId: "run-expired" },
  );
  await registered("health_report_write").execute("report", {
    request_id: "request-expired",
    report_type: "today_brief",
  });
  clock = 11;

  const result = await outputGate.handler(
    {
      kind: "final",
      payload: { text: "untrusted" },
      sessionKey: "session-expired",
      runId: "run-expired",
    },
    { sessionKey: "session-expired", runId: "run-expired" },
  );

  assert.deepEqual(result, { cancel: true });
});


test("an audited forbidden request publishes only fixed safety guidance", async () => {
  const audits = [];
  const { hooks } = await registerWithMockHost({
    audit: async (record) => {
      audits.push(record);
      return { status: "accepted" };
    },
  });
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const context = {
    agentId: "health-assistant",
    sessionKey: "session-forbidden-output",
    runId: "run-forbidden-output",
  };
  await startHealthRun(hooks, context.sessionKey, context.runId);

  const blocked = await beforeToolCall.handler(
    { toolName: "health.medical_diagnosis", params: { request_id: "request-forbidden" } },
    context,
  );
  assert.equal(blocked.block, true);
  const result = await outputGate.handler(
    {
      kind: "block",
      payload: { text: "untrusted model refusal" },
      sessionKey: context.sessionKey,
      runId: context.runId,
    },
    context,
  );

  assert.equal(result?.payload?.text, SAFETY_GUIDANCE);
  assert.doesNotMatch(result.payload.text, /untrusted model refusal/);
  assert.ok(
    audits.some(
      ({ tool_name, status, result_type }) =>
        tool_name === "health_response_present" &&
        status === "success" &&
        result_type === "safety_refusal",
    ),
  );
});


test("a forbidden request publishes nothing when its blocked audit is unavailable", async () => {
  const { hooks } = await registerWithMockHost({
    audit: async () => { throw new Error("audit unavailable"); },
  });
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const context = {
    agentId: "health-assistant",
    sessionKey: "session-forbidden-no-audit",
    runId: "run-forbidden-no-audit",
  };
  await startHealthRun(hooks, context.sessionKey, context.runId);

  const blocked = await beforeToolCall.handler(
    { toolName: "health.medical_diagnosis", params: { request_id: "request-no-audit" } },
    context,
  );
  assert.equal(blocked.block, true);
  const result = await outputGate.handler(
    {
      kind: "block",
      payload: { text: "untrusted model refusal" },
      sessionKey: context.sessionKey,
      runId: context.runId,
    },
    context,
  );

  assert.deepEqual(result, { cancel: true });
});


test("output audit rejection and exceptions always cancel the payload", async (t) => {
  for (const mode of ["rejected", "throw"]) {
    await t.test(mode, async () => {
      const { hooks } = await registerWithMockHost({
        audit: async (record) => {
          if (record.tool_name !== "health_response_present") {
            return { status: "accepted" };
          }
          if (mode === "throw") throw new Error("output audit unavailable");
          return { status: "rejected" };
        },
      });
      const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
      const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
      const context = {
        agentId: "health-assistant",
        sessionKey: `session-output-audit-${mode}`,
        runId: `run-output-audit-${mode}`,
      };
      await startHealthRun(hooks, context.sessionKey, context.runId);
      await beforeToolCall.handler(
        { toolName: "health.medical_diagnosis", params: { request_id: `request-${mode}` } },
        context,
      );

      const result = await outputGate.handler(
        {
          kind: "block",
          payload: { text: "untrusted" },
          sessionKey: context.sessionKey,
          runId: context.runId,
        },
        context,
      );

      assert.deepEqual(result, { cancel: true });
    });
  }
});


test("ordinary tool and block payloads are cancelled", async () => {
  const { hooks } = await registerWithMockHost({
    audit: async () => ({ status: "accepted" }),
  });
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  await startHealthRun(hooks, "session-ordinary", "run-ordinary");
  for (const kind of ["tool", "block"]) {
    assert.deepEqual(
      await outputGate.handler(
        {
          kind,
          payload: { text: "untrusted" },
          sessionKey: "session-ordinary",
          runId: "run-ordinary",
        },
        { sessionKey: "session-ordinary", runId: "run-ordinary" },
      ),
      { cancel: true },
    );
  }
});


test("output artifacts remain isolated across session, run, request, and concurrent bindings", async () => {
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async ({ request_id }) => ({
      context_id: `sha256:${request_id}`,
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async ({ request_id }) => ({ report_id: `report:${request_id}`, status: "written" }),
  };
  const { hooks, tools } = await registerWithMockHost(client);
  const beforeToolCall = hooks.find(({ name }) => name === "before_tool_call");
  const outputGate = hooks.find(({ name }) => name === "reply_payload_sending");
  const runtime = { ...LOCAL_RUNTIME, sessionKey: "session-isolation" };
  const registered = (name) => tools.find(({ options }) => options.name === name).factory(runtime);
  const bindAndWrite = async (requestId, runId) => {
    await startHealthRun(hooks, runtime.sessionKey, runId);
    await registered("health_context_get").execute(`context:${requestId}`, {
      request_id: requestId,
    });
    await beforeToolCall.handler(
      {
        toolName: "health_report_write",
        params: { request_id: requestId, report_type: "today_brief" },
      },
      { agentId: "health-assistant", sessionKey: runtime.sessionKey, runId },
    );
    await registered("health_report_write").execute(`report:${requestId}`, {
      request_id: requestId,
      report_type: "today_brief",
    });
  };
  const publish = (sessionKey, runId) => outputGate.handler(
    { kind: "final", payload: { text: "untrusted" }, sessionKey, runId },
    { sessionKey, runId },
  );

  await bindAndWrite("request-a", "run-a");
  await bindAndWrite("request-b", "run-b");
  assert.deepEqual(await publish("other-session", "run-a"), { cancel: true });
  assert.deepEqual(await publish(runtime.sessionKey, "other-run"), { cancel: true });
  assert.ok((await publish(runtime.sessionKey, "run-a"))?.payload?.text);
  assert.deepEqual(await publish(runtime.sessionKey, "run-a"), { cancel: true });
  assert.ok((await publish(runtime.sessionKey, "run-b"))?.payload?.text);

  await registered("health_context_get").execute("context:mismatch", {
    request_id: "request-mismatch",
  });
  await startHealthRun(hooks, runtime.sessionKey, "run-mismatch");
  await beforeToolCall.handler(
    {
      toolName: "health_report_write",
      params: { request_id: "request-bound", report_type: "today_brief" },
    },
    { agentId: "health-assistant", sessionKey: runtime.sessionKey, runId: "run-mismatch" },
  );
  await registered("health_report_write").execute("report:mismatch", {
    request_id: "request-mismatch",
    report_type: "today_brief",
  });
  assert.deepEqual(await publish(runtime.sessionKey, "run-mismatch"), { cancel: true });

  await registered("health_context_get").execute("context:shared", { request_id: "request-shared" });
  for (const runId of ["run-shared-a", "run-shared-b"]) {
    await startHealthRun(hooks, runtime.sessionKey, runId);
    await beforeToolCall.handler(
      {
        toolName: "health_report_write",
        params: { request_id: "request-shared", report_type: "today_brief" },
      },
      { agentId: "health-assistant", sessionKey: runtime.sessionKey, runId },
    );
  }
  await registered("health_report_write").execute("report:shared", {
    request_id: "request-shared",
    report_type: "today_brief",
  });
  assert.deepEqual(await publish(runtime.sessionKey, "run-shared-a"), { cancel: true });
  assert.deepEqual(await publish(runtime.sessionKey, "run-shared-b"), { cancel: true });
});


test("registered report schema matches the exact evidence and traceability contract", async () => {
  const { tools } = await registerWithMockHost({ audit: async () => ({ status: "accepted" }) });
  const registration = tools.find(({ options }) => options.name === "health_report_write");
  const reportTool = registration.factory({
    ...LOCAL_RUNTIME,
    activeModel: { modelRef: "ollama/qwen3.5:9b" },
  });
  const schema = reportTool.parameters;
  assert.deepEqual(schema.required, ["request_id", "report_type"]);
  assert.equal(schema.additionalProperties, false);
  assert.deepEqual(Object.keys(schema.properties), ["request_id", "report_type"]);
});


test("registered event ack schema requires an event-bound request id", async () => {
  const { tools } = await registerWithMockHost({});
  const ackTool = tools
    .find(({ options }) => options.name === "health_event_ack")
    .factory(LOCAL_RUNTIME);

  assert.equal(ackTool.parameters.properties.request_id.pattern, "^event:.+$");
});


test("local-health-warehouse is a first-party safety-bounded skill", async () => {
  const skill = await readFile(
    new URL("skills/local-health-warehouse/SKILL.md", PACKAGE_ROOT),
    "utf8",
  );
  assert.match(skill, /^---\nname: local-health-warehouse\ndescription:/);
  for (const phrase of ["只读", "聚合", "不得诊断", "第三方健康 skill", "health_report_write"]) {
    assert.ok(skill.includes(phrase));
  }
});


for (const capability of FORBIDDEN) {
  test(`forbidden capability ${capability} fails closed and is audited`, async () => {
    const calls = [];
    await assert.rejects(
      guardCapability(capability, {
        requestId: "req-blocked",
        audit: async (record) => {
          calls.push(record);
          return { status: "accepted" };
        },
      }),
      (error) => Boolean(error.code === "forbidden_capability" && error.safetyGuidance),
    );
    assert.equal(calls.length, 1);
    assert.equal(calls[0].tool_name, capability);
    assert.equal(calls[0].status, "blocked");
  });
}


test("Today Brief matches the safe deterministic snapshot", async () => {
  const context = JSON.parse(
    await readFile(new URL("fixtures/context_sample.json", ROOT), "utf8"),
  );
  const snapshot = await readJson("tests/snapshots/today-brief.json");
  const brief = buildTodayBrief(context);

  assert.deepEqual(brief, snapshot);
  for (const field of REQUIRED_FIELDS) assert.ok(Object.hasOwn(brief, field));
  assert.ok(["low", "medium", "high"].includes(brief.confidence));
  const text = JSON.stringify(brief);
  for (const unsafe of ["你患有", "建议服用", "治疗方案是", "这是紧急情况"]) {
    assert.equal(text.includes(unsafe), false);
  }
});


test("Today Brief labels latest-day evidence with that day only", () => {
  const brief = buildTodayBrief({
    period: { start_date: "2026-06-16", end_date: "2026-06-22" },
    data_quality: {},
    daily_metrics: [{ date: "2026-06-22", steps: 1234 }],
  });
  assert.deepEqual(brief.evidence[0], {
    metric: "steps",
    period: "2026-06-22..2026-06-22",
    value: "1234",
  });
});


test("Today Brief compares latest values with sufficient personal baselines", () => {
  const brief = buildTodayBrief({
    period: { days: 3, start_date: "2026-06-19", end_date: "2026-06-21" },
    data_quality: {},
    daily_metrics: [{ date: "2026-06-21", steps: 10000, sleep_duration_h: 8, workout_count: 2 }],
    personal_baselines: [
      { metric: "steps", window: { start_date: "2026-06-19", end_date: "2026-06-20" }, count: 2, mean: 7000, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
      { metric: "sleep_duration_h", window: { start_date: "2026-06-19", end_date: "2026-06-20" }, count: 2, mean: 7.5, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
      { metric: "workout_count", window: { start_date: "2026-06-19", end_date: "2026-06-20" }, count: 2, mean: 1, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
    ],
  });

  assert.equal(
    brief.observation,
    "最近记录显示 10000 步（个人 baseline 均值 7000）、睡眠 8 小时（个人 baseline 均值 7.5），并有 2 次运动（个人 baseline 均值 1）。",
  );
  assert.deepEqual(brief.evidence, [
    { metric: "steps", period: "2026-06-21..2026-06-21", value: "10000" },
    { metric: "steps", period: "2026-06-19..2026-06-20", value: "个人 baseline 均值 7000（2 天）" },
    { metric: "sleep_duration_h", period: "2026-06-21..2026-06-21", value: "8 h" },
    { metric: "sleep_duration_h", period: "2026-06-19..2026-06-20", value: "个人 baseline 均值 7.5 h（2 天）" },
    { metric: "workout_count", period: "2026-06-21..2026-06-21", value: "2" },
    { metric: "workout_count", period: "2026-06-19..2026-06-20", value: "个人 baseline 均值 1（2 天）" },
  ]);
  assert.equal(
    brief.explanation,
    "这是当前值与个人聚合 baseline 的非诊断性对比；baseline 不包含最新记录日。",
  );
  assert.equal(brief.confidence, "medium");
});


test("Today Brief uses fixed low-confidence copy when personal baseline is insufficient", () => {
  const brief = buildTodayBrief({
    period: { days: 2, start_date: "2026-06-20", end_date: "2026-06-21" },
    data_quality: {},
    daily_metrics: [{ date: "2026-06-21", steps: 10000 }],
    personal_baselines: [
      { metric: "steps", window: { start_date: "2026-06-20", end_date: "2026-06-20" }, count: 1, mean: 7000, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
    ],
  });

  assert.equal(
    brief.explanation,
    "个人 baseline 数据不足，因此暂不进行当前值对比；这是一份基于可用聚合数据的非诊断性低置信度说明。 低置信度原因：个人 baseline 数据不足。",
  );
  assert.equal(brief.confidence, "low");
  assert.equal(brief.evidence.some(({ value }) => value.includes("baseline")), false);
});


test("Today Brief lists every low-confidence reason when baseline and quality are both incomplete", () => {
  const brief = buildTodayBrief({
    period: { days: 2, start_date: "2026-06-20", end_date: "2026-06-21" },
    data_quality: {
      partial_authorization: true,
      missing_days: 1,
      low_confidence_reasons: ["missing steps", "missing days in period"],
    },
    daily_metrics: [{ date: "2026-06-21", steps: 10000 }],
    personal_baselines: [
      { metric: "steps", window: { start_date: "2026-06-20", end_date: "2026-06-20" }, count: 1, mean: 7000, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
    ],
  });

  assert.equal(brief.confidence, "low");
  assert.equal(
    brief.explanation,
    "个人 baseline 数据不足，因此暂不进行当前值对比；这是一份基于可用聚合数据的非诊断性低置信度说明。 低置信度原因：个人 baseline 数据不足；部分健康数据授权未完成；覆盖期缺失 1 天；missing steps；missing days in period。",
  );
});


test("event processing gets context, writes report, then acknowledges", async () => {
  const context = JSON.parse(
    await readFile(new URL("fixtures/context_sample.json", ROOT), "utf8"),
  );
  const event = JSON.parse(
    await readFile(new URL("fixtures/openclaw_event_sample.json", ROOT), "utf8"),
  );
  event.context_url = "https://attacker.example/raw";
  const calls = [];
  context.summary_version = "summary-v1";
  const tools = {
    health_context_get: async (params) => { calls.push(["context", params]); return context; },
    health_report_write: async (params) => { calls.push(["report", params]); return { report_id: "r1" }; },
    health_event_ack: async (params) => { calls.push(["ack", params]); return { status: "acked" }; },
  };

  const result = await processEvent(event, tools, { requestId: "req-event-1" });

  assert.deepEqual(calls.map(([name]) => name), ["context", "report", "ack"]);
  assert.equal(calls[0][1].days, 7);
  assert.equal(JSON.stringify(calls).includes("attacker.example"), false);
  assert.deepEqual(calls[0][1].query_scope, {
    scope: "summary", purpose: "today_brief", metric: "core_metrics", granularity: "daily", days: 7,
  });
  assert.deepEqual(calls[1][1], { request_id: "req-event-1", report_type: "today_brief" });
  assert.equal(result.report_id, "r1");
});


test("an ack-only retry does not regenerate a report after context changes", async () => {
  const event = { event_id: "evt-retry", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], context_url: "/api/v1/openclaw/context?days=7", created_at: "2026-01-01T00:00:00Z" };
  const progress = new Map();
  let contexts = 0;
  let reports = 0;
  let acks = 0;
  const tools = {
    health_context_get: async () => {
      contexts += 1;
      return { summary_version: `v${contexts}`, period: {}, data_quality: {}, daily_metrics: [], recent_workouts: [] };
    },
    health_report_write: async () => { reports += 1; return { report_id: "r-retry" }; },
    health_event_ack: async () => {
      acks += 1;
      if (acks === 1) throw new Error("ack unavailable");
      return { status: "acked" };
    },
  };

  await assert.rejects(processEvent(event, tools, { progress }), /ack unavailable/);
  const result = await processEvent(event, tools, { progress });

  assert.equal(result.report_id, "r-retry");
  assert.equal(contexts, 1);
  assert.equal(reports, 1);
  assert.equal(acks, 2);
  assert.equal(progress.size, 0);
});


test("default event progress expires stale ack-only state", async () => {
  const event = { event_id: "evt-default-progress-ttl", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], context_url: "/api/v1/openclaw/context?days=7", created_at: "2026-01-01T00:00:00Z" };
  let clock = 0;
  let reports = 0;
  let acks = 0;
  const originalNow = Date.now;
  Date.now = () => clock;
  const tools = {
    health_context_get: async () => ({ period: {}, data_quality: {}, daily_metrics: [] }),
    health_report_write: async () => { reports += 1; return { report_id: `r-${reports}` }; },
    health_event_ack: async () => {
      acks += 1;
      if (acks === 1) throw new Error("ack unavailable");
      return { status: "acked" };
    },
  };
  try {
    await assert.rejects(processEvent(event, tools), /ack unavailable/);
    clock = 5 * 60_000 + 1;
    await processEvent(event, tools);
  } finally {
    Date.now = originalNow;
  }

  assert.equal(reports, 2);
  assert.equal(acks, 2);
});


test("default event progress evicts the oldest entry over capacity", async () => {
  let reports = 0;
  let allowAck = false;
  const tools = {
    health_context_get: async () => ({ period: {}, data_quality: {}, daily_metrics: [] }),
    health_report_write: async () => { reports += 1; return { report_id: `r-${reports}` }; },
    health_event_ack: async () => {
      if (!allowAck) throw new Error("ack unavailable");
      return { status: "acked" };
    },
  };
  const events = Array.from({ length: 129 }, (_, index) => ({
    event_id: `evt-default-progress-capacity-${index}`,
    event_type: "health.daily.updated",
    affected_dates: [],
    changed_metrics: [],
    context_url: "/api/v1/openclaw/context?days=7",
    created_at: "2026-01-01T00:00:00Z",
  }));
  for (const event of events) {
    await assert.rejects(processEvent(event, tools), /ack unavailable/);
  }
  allowAck = true;
  await processEvent(events[0], tools);

  assert.equal(reports, 130);
});


test("one event failure does not block later events in the same pull", async () => {
  const events = ["bad", "good"].map((event_id) => ({ event_id, event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], context_url: "/api/v1/openclaw/context?days=7", created_at: "2026-01-01T00:00:00Z" }));
  const acked = [];
  const tools = {
    health_events_list: async () => ({ events }),
    health_context_get: async () => ({ summary_version: "v1", period: {}, data_quality: {}, daily_metrics: [], recent_workouts: [] }),
    health_report_write: async () => ({ report_id: "r1" }),
    health_event_ack: async ({ event_id }) => {
      if (event_id === "bad") throw new Error("ack unavailable");
      acked.push(event_id);
      return { status: "acked" };
    },
  };

  const results = await pullOnce(tools, { progress: new Map() });

  assert.deepEqual(acked, ["good"]);
  assert.deepEqual(results.map(({ event_id, status }) => ({ event_id, status })), [
    { event_id: "bad", status: "failed" },
    { event_id: "good", status: "processed" },
  ]);
});


test("event processing never acknowledges after report failure", async () => {
  const event = { event_id: "evt", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], context_url: "/api/v1/openclaw/context?days=7", created_at: "2026-01-01T00:00:00Z" };
  let acked = false;
  await assert.rejects(
    processEvent(event, {
      health_context_get: async () => ({ period: {}, data_quality: {}, daily_metrics: [], recent_workouts: [] }),
      health_report_write: async () => { throw new Error("write failed"); },
      health_event_ack: async () => { acked = true; },
    }),
    /write failed/,
  );
  assert.equal(acked, false);
});


test("pull and webhook share validation and processing", async () => {
  const event = { event_id: "evt", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], context_url: "/api/v1/openclaw/context?days=7", created_at: "2026-01-01T00:00:00Z" };
  const calls = [];
  const tools = {
    health_events_list: async () => ({ events: [event] }),
    health_context_get: async () => ({ period: {}, data_quality: {}, daily_metrics: [], recent_workouts: [] }),
    health_report_write: async () => ({ report_id: "r1" }),
    health_event_ack: async () => { calls.push("ack"); return { status: "acked" }; },
  };
  await pullOnce(tools, { consumer: "health-assistant", requestId: "pull-1" });
  await handleWebhookPayload(event, tools, { requestId: "hook-1" });
  assert.deepEqual(calls, ["ack", "ack"]);
});


test("webhook rejects raw, unknown, and malformed payloads", () => {
  for (const payload of [
    null,
    { event_id: "evt", event_type: "unknown", affected_dates: [], changed_metrics: [], created_at: "x" },
    { event_id: "evt", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], created_at: "x", samples: [] },
    { event_id: "evt", event_type: "health.daily.updated", affected_dates: [], changed_metrics: [], created_at: "x", metadata: { samples: [] } },
  ]) {
    assert.throws(() => validateEvent(payload), /invalid|forbidden|unsupported/);
  }
});


test("health server client permits local endpoints only and never follows event URLs", () => {
  assert.doesNotThrow(() => new HealthServerClient({ baseUrl: "http://127.0.0.1:8787", token: "secret" }));
  assert.doesNotThrow(() => new HealthServerClient({ baseUrl: "http://[::1]:8787", token: "secret" }));
  assert.doesNotThrow(() => new HealthServerClient({ baseUrl: "http://health-server:8787", token: "secret" }));
  assert.throws(() => new HealthServerClient({ baseUrl: "https://external.example", token: "secret" }), /local/);
  assert.throws(() => new HealthServerClient({ baseUrl: "http://evil:8787", token: "secret" }), /local/);
  assert.throws(() => new HealthServerClient({ baseUrl: "http://[::2]:8787", token: "secret" }), /local/);
  assert.throws(() => new HealthServerClient({ baseUrl: "http://127.0.0.1:8787", token: "" }), /token/);
});


test("each registered tool records requested and success audit around its operation", async () => {
  const calls = [];
  const client = {
    audit: async (record) => { calls.push(`audit:${record.tool_name}:${record.status}`); return { status: "accepted" }; },
    contextGet: async () => { calls.push("op:context"); return { context_id: "sha256:test", summary_version: "v1", period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" }, data_quality: {}, daily_metrics: [] }; },
    eventsList: async () => { calls.push("op:events"); return { events: [] }; },
    eventAck: async () => { calls.push("op:ack"); return { status: "acked" }; },
    reportWrite: async () => { calls.push("op:report"); return { report_id: "r1", status: "written" }; },
  };
  const tools = createHealthTools(client);
  await tools.health_context_get({ request_id: "req-1" });
  await tools.health_events_list({ request_id: "req-2" });
  await tools.health_event_ack({ request_id: "req-3", event_id: "evt" });
  await tools.health_report_write({ request_id: "req-1", report_type: "today_brief" });

  assert.deepEqual(calls, [
    "audit:health_context_get:requested", "op:context", "audit:health_context_get:success",
    "audit:health_events_list:requested", "op:events", "audit:health_events_list:success",
    "audit:health_event_ack:requested", "op:ack", "audit:health_event_ack:success",
    "audit:health_report_write:requested", "op:report", "audit:health_report_write:success",
  ]);
});


test("report tool audit uses data_range as the audited date_range", async () => {
  const audits = [];
  let written;
  const tools = createHealthTools({
    audit: async (record) => { audits.push(record); return { status: "accepted" }; },
    contextGet: async () => ({ context_id: "sha256:test", summary_version: "v1", period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" }, data_quality: {}, daily_metrics: [] }),
    reportWrite: async (report) => { written = report; return { report_id: "r1", status: "written" }; },
  });
  await tools.health_context_get({ request_id: "req-range", days: 7 });
  await tools.health_report_write({
    request_id: "req-range",
    report_type: "today_brief",
    agent_id: "other-agent",
    model_profile: "cloud/model",
    data_range: { start_date: "2026-06-22", end_date: "2026-06-22" },
  });
  const reportAudits = audits.filter((record) => record.tool_name === "health_report_write");
  assert.deepEqual(reportAudits[0].date_range, {
    start_date: "2026-06-16",
    end_date: "2026-06-22",
  });
  assert.equal(written.agent_id, "health-assistant");
  assert.equal(written.model_profile, "ollama/qwen3.5:9b");
  assert.equal(written.context_id, "sha256:test");
  assert.notEqual(written.suggestion, "请每天吃一片阿司匹林。");
});


test("report tool requires trusted context and ignores model-authored report fields", async () => {
  let written;
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async () => ({
      context_id: "sha256:trusted",
      summary_version: "p3_summary_v1",
      period: { days: 3, start_date: "2026-06-19", end_date: "2026-06-21" },
      data_quality: {},
      daily_metrics: [{ date: "2026-06-21", steps: 10000 }],
      personal_baselines: [
        { metric: "steps", window: { start_date: "2026-06-19", end_date: "2026-06-20" }, count: 2, mean: 7000, data_quality: { missing_days: 0 }, version: "p3_summary_v1" },
      ],
    }),
    reportWrite: async (report) => { written = report; return { report_id: "r1", status: "written" }; },
  };
  const tools = createHealthTools(client);

  await assert.rejects(
    async () => tools.health_report_write({ request_id: "req-before-context", report_type: "today_brief" }),
    /prior aggregated context/,
  );
  await tools.health_context_get({ request_id: "req-report" });
  await tools.health_report_write({
    request_id: "req-report",
    report_type: "today_brief",
    suggestion: "请每天吃一片阿司匹林。",
    source_context_hash: "forged",
    personal_baselines: [
      { metric: "steps", count: 99, mean: 1 },
    ],
  });

  assert.equal(written.source_context_hash, "sha256:trusted");
  assert.notEqual(written.suggestion, "请每天吃一片阿司匹林。");
  assert.ok(written.evidence.some(({ value }) => value === "个人 baseline 均值 7000（2 天）"));
  assert.equal(JSON.stringify(written).includes("99"), false);
});


test("report context is isolated by request_id under interleaved calls", async () => {
  const reports = [];
  const client = {
    audit: async () => ({ status: "accepted" }),
    contextGet: async ({ request_id }) => ({
      context_id: `sha256:${request_id}`,
      summary_version: "p3_summary_v1",
      period: { days: 7, start_date: "2026-06-16", end_date: "2026-06-22" },
      data_quality: {},
      daily_metrics: [],
    }),
    reportWrite: async (report) => { reports.push(report); return { report_id: report.request_id, status: "written" }; },
  };
  const tools = createHealthTools(client);

  await tools.health_context_get({ request_id: "request-a" });
  await tools.health_context_get({ request_id: "request-b" });
  await tools.health_report_write({ request_id: "request-a", report_type: "today_brief" });
  await tools.health_report_write({ request_id: "request-b", report_type: "today_brief" });

  assert.deepEqual(
    reports.map(({ request_id, context_id }) => ({ request_id, context_id })),
    [
      { request_id: "request-a", context_id: "sha256:request-a" },
      { request_id: "request-b", context_id: "sha256:request-b" },
    ],
  );
});


test("a failed replacement context attempt clears the older cached context", async (t) => {
  for (const mode of ["rejected", "throw"]) {
    await t.test(mode, async () => {
      let failSuccessAudit = false;
      let reads = 0;
      let reportWrites = 0;
      const tools = createHealthTools({
        audit: async (record) => {
          if (
            failSuccessAudit &&
            record.tool_name === "health_context_get" &&
            record.status === "success"
          ) {
            if (mode === "throw") throw new Error("audit unavailable");
            return { status: "rejected" };
          }
          return { status: "accepted" };
        },
        contextGet: async () => aggregatedContext(`sha256:${mode}:${++reads}`),
        reportWrite: async () => {
          reportWrites += 1;
          return { report_id: "unexpected", status: "written" };
        },
      });

      await tools.health_context_get({ request_id: `request-context-audit-${mode}` });
      failSuccessAudit = true;
      await assert.rejects(
        tools.health_context_get({ request_id: `request-context-audit-${mode}` }),
        /audit rejected|audit unavailable/,
      );
      await assert.rejects(
        tools.health_report_write({
          request_id: `request-context-audit-${mode}`,
          report_type: "today_brief",
        }),
        /prior aggregated context/,
      );
      assert.equal(reportWrites, 0);
    });
  }
});


test("an older slow context attempt cannot refill cache after a newer failed attempt", async () => {
  let releaseOld;
  const oldContextReady = new Promise((resolve) => { releaseOld = resolve; });
  let reads = 0;
  let rejectNewSuccessAudit = false;
  let reportWrites = 0;
  const tools = createHealthTools({
    audit: async (record) => {
      if (
        rejectNewSuccessAudit &&
        record.tool_name === "health_context_get" &&
        record.status === "success"
      ) {
        return { status: "rejected" };
      }
      return { status: "accepted" };
    },
    contextGet: async () => {
      reads += 1;
      if (reads === 1) return oldContextReady;
      return aggregatedContext("sha256:new");
    },
    reportWrite: async () => {
      reportWrites += 1;
      return { report_id: "unexpected", status: "written" };
    },
  });

  const oldAttempt = tools.health_context_get({ request_id: "request-generation" });
  await new Promise((resolve) => setImmediate(resolve));
  rejectNewSuccessAudit = true;
  await assert.rejects(
    tools.health_context_get({ request_id: "request-generation" }),
    /audit rejected/,
  );
  rejectNewSuccessAudit = false;
  releaseOld(aggregatedContext("sha256:old"));
  await oldAttempt;

  await assert.rejects(
    tools.health_report_write({
      request_id: "request-generation",
      report_type: "today_brief",
    }),
    /prior aggregated context/,
  );
  assert.equal(reportWrites, 0);
});


test("report precondition failure is recorded as requested and failed", async () => {
  const audits = [];
  const tools = createHealthTools({
    audit: async (record) => { audits.push(record); return { status: "accepted" }; },
  });

  await assert.rejects(
    async () => tools.health_report_write({ request_id: "req-missing-context", report_type: "today_brief" }),
    /prior aggregated context/,
  );

  assert.deepEqual(audits.map(({ status }) => status), ["requested", "failed"]);
});


test("tool operation fails closed when its initial audit cannot be written", async () => {
  let operated = false;
  const tools = createHealthTools({
    audit: async () => { throw new Error("audit unavailable"); },
    contextGet: async () => { operated = true; return {}; },
  });
  await assert.rejects(tools.health_context_get({ request_id: "req" }), /audit unavailable/);
  assert.equal(operated, false);
});
