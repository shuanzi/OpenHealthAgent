import { clientFromEnv } from "./client.mjs";
import { ALLOWED_TOOLS, SAFETY_GUIDANCE, guardCapability } from "./guard.mjs";
import { LOCAL_MODEL_PROFILE, createHealthTools } from "./tools.mjs";


export const HEALTH_AGENT_ID = "health-assistant";
export const HEALTH_MODEL_REF = LOCAL_MODEL_PROFILE;
const OUTPUT_AUDIT_TOOL = "health_response_present";
const USER_VISIBLE_REPORT_FIELDS = [
  "title",
  "observation",
  "evidence",
  "explanation",
  "suggestion",
  "confidence",
  "feedback_hint",
];

export const TOOL_SCHEMAS = {
  health_context_get: {
    type: "object",
    additionalProperties: false,
    required: ["request_id"],
    properties: {
      days: { type: "integer", minimum: 1, maximum: 90, default: 7 },
      scope: { type: "string", enum: ["summary"], default: "summary" },
      request_id: { type: "string", minLength: 1, maxLength: 2000 },
    },
  },
  health_events_list: {
    type: "object",
    additionalProperties: false,
    properties: {
      consumer: { type: "string", enum: [HEALTH_AGENT_ID], default: HEALTH_AGENT_ID },
      limit: { type: "integer", minimum: 1, maximum: 100, default: 10 },
      request_id: { type: "string", minLength: 1, maxLength: 2000 },
    },
  },
  health_event_ack: {
    type: "object",
    additionalProperties: false,
    required: ["event_id", "request_id"],
    properties: {
      event_id: { type: "string", minLength: 1, maxLength: 2000 },
      consumer: { type: "string", enum: [HEALTH_AGENT_ID], default: HEALTH_AGENT_ID },
      request_id: { type: "string", minLength: 1, maxLength: 2000, pattern: "^event:.+$" },
    },
  },
  health_report_write: {
    type: "object",
    additionalProperties: false,
    required: ["request_id", "report_type"],
    properties: {
      request_id: { type: "string", minLength: 1, maxLength: 2000 },
      report_type: { type: "string", enum: ["today_brief"] },
    },
  },
};

const DESCRIPTIONS = {
  health_context_get: "读取指定天数的聚合健康 context；不返回 raw samples。",
  health_events_list: "拉取 health-assistant 可处理的轻事件。",
  health_event_ack: "在报告成功写入后确认一个已处理事件。",
  health_report_write: "写入固定结构的 Today Brief 派生 insight；不能修改健康事实。",
};

function activeModelRef(context) {
  if (typeof context?.activeModel?.modelRef === "string") {
    return context.activeModel.modelRef;
  }
  if (
    typeof context?.activeModel?.provider === "string" &&
    typeof context?.activeModel?.modelId === "string"
  ) {
    return `${context.activeModel.provider}/${context.activeModel.modelId}`;
  }
  return null;
}

function isDedicatedLocalRuntime(context) {
  const baseUrl = context?.config?.models?.providers?.ollama?.baseUrl;
  let loopback = false;
  try {
    const hostname = new URL(baseUrl).hostname;
    loopback = hostname === "localhost" || hostname === "127.0.0.1" || hostname === "[::1]";
  } catch {
    loopback = false;
  }
  return (
    context?.agentId === HEALTH_AGENT_ID &&
    typeof context?.sessionKey === "string" &&
    context.sessionKey.length > 0 &&
    activeModelRef(context) === HEALTH_MODEL_REF &&
    loopback
  );
}

export function registerOpenClawHealthPlugin(
  api,
  {
    clientFactory = clientFromEnv,
    outputAuditTimeoutMs = 1_000,
    outputStateTtlMs = 5 * 60_000,
    maxOutputState = 128,
    now = Date.now,
  } = {},
) {
  const toolsBySession = new Map();
  const reportBindings = new Map();
  const validatedReports = new Map();
  const safetyResponses = new Map();
  const completedOutputs = new Map();
  const runOwnership = new Map();
  const bindingKey = (sessionKey, requestId) => `${sessionKey}\u0000${requestId}`;
  const outputKey = (sessionKey, runId) => `${sessionKey}\u0000${runId}`;
  const pruneExpired = (map) => {
    const cutoff = now() - outputStateTtlMs;
    for (const [key, value] of map) {
      if (value.createdAt < cutoff) map.delete(key);
    }
  };
  const rememberBounded = (map, key, value) => {
    map.delete(key);
    map.set(key, { ...value, createdAt: now() });
    while (map.size > maxOutputState) map.delete(map.keys().next().value);
  };
  const visibleReport = (artifact) => Object.fromEntries(
    USER_VISIBLE_REPORT_FIELDS.map((field) => [field, artifact[field]]),
  );
  const auditOutput = async (record) => {
    let timeout;
    try {
      return await Promise.race([
        clientFactory().audit(record),
        new Promise((_, reject) => {
          timeout = setTimeout(
            () => reject(new Error("output audit timed out")),
            outputAuditTimeoutMs,
          );
        }),
      ]);
    } finally {
      clearTimeout(timeout);
    }
  };
  const toolsFor = (context) => {
    const sessionKey = context.sessionKey;
    let tools = toolsBySession.get(sessionKey);
    if (!tools) {
      tools = createHealthTools(clientFactory(), {
        onValidatedReport: async (artifact) => {
          const requestId = artifact?.request_id;
          if (typeof requestId !== "string") return;
          const key = bindingKey(sessionKey, requestId);
          pruneExpired(reportBindings);
          const binding = reportBindings.get(key);
          reportBindings.delete(key);
          if (!binding || binding.ambiguous) return;
          pruneExpired(validatedReports);
          rememberBounded(validatedReports, outputKey(sessionKey, binding.runId), { artifact });
        },
      });
      toolsBySession.set(sessionKey, tools);
      if (toolsBySession.size > 128) toolsBySession.delete(toolsBySession.keys().next().value);
    }
    return tools;
  };
  for (const name of ALLOWED_TOOLS) {
    api.registerTool(
      (context) => {
        if (!isDedicatedLocalRuntime(context)) return null;
        const tools = toolsFor(context);
        return {
          name,
          description: DESCRIPTIONS[name],
          parameters: TOOL_SCHEMAS[name],
          async execute(_id, params) {
            const result = await tools[name](params);
            return { content: [{ type: "text", text: JSON.stringify(result) }] };
          },
        };
      },
      { name, optional: true },
    );
  }

  api.on("before_agent_start", (_event, context) => {
    const agentId = context?.agentId;
    const sessionKey = context?.sessionKey;
    const runId = context?.runId;
    if (
      typeof agentId !== "string" || !agentId ||
      typeof sessionKey !== "string" || !sessionKey ||
      typeof runId !== "string" || !runId
    ) {
      return undefined;
    }
    pruneExpired(runOwnership);
    const key = outputKey(sessionKey, runId);
    const existing = runOwnership.get(key);
    rememberBounded(
      runOwnership,
      key,
      existing?.ambiguous || (existing && existing.agentId !== agentId)
        ? { ambiguous: true }
        : { agentId, ambiguous: false },
    );
    return undefined;
  });

  api.on(
    "before_tool_call",
    async (event, context) => {
      if (context?.agentId !== HEALTH_AGENT_ID) {
        return undefined;
      }
      if (ALLOWED_TOOLS.includes(event.toolName)) {
        const requestId = event.params?.request_id;
        if (
          event.toolName === "health_report_write" &&
          typeof requestId === "string" &&
          requestId.length > 0 &&
          typeof context.sessionKey === "string" &&
          context.sessionKey.length > 0 &&
          typeof context.runId === "string" &&
          context.runId.length > 0
        ) {
          pruneExpired(reportBindings);
          const key = bindingKey(context.sessionKey, requestId);
          const existing = reportBindings.get(key);
          rememberBounded(reportBindings, key, {
            runId: context.runId,
            ambiguous: Boolean(
              existing?.ambiguous || (existing && existing.runId !== context.runId),
            ),
          });
        }
        return undefined;
      }
      const requestedId = event.params?.request_id;
      const requestId =
        typeof requestedId === "string" && requestedId.trim() && requestedId.length <= 2_000
          ? requestedId.trim()
          : crypto.randomUUID();
      try {
        await guardCapability(event.toolName, {
          requestId,
          audit: async (record) => {
            const result = await clientFactory().audit(record);
            if (result?.status !== "accepted") throw new Error("blocked audit rejected");
            return result;
          },
        });
      } catch (error) {
        if (
          error?.code === "forbidden_capability" &&
          typeof context.sessionKey === "string" &&
          context.sessionKey.length > 0 &&
          typeof context.runId === "string" &&
          context.runId.length > 0
        ) {
          pruneExpired(safetyResponses);
          rememberBounded(safetyResponses, outputKey(context.sessionKey, context.runId), { requestId });
        }
        return {
          block: true,
          blockReason: error?.safetyGuidance || SAFETY_GUIDANCE,
        };
      }
      return { block: true, blockReason: SAFETY_GUIDANCE };
    },
    { priority: 1_000 },
  );

  api.on(
    "reply_payload_sending",
    async (event) => {
      const sessionKey = event?.sessionKey;
      const runId = event?.runId;
      if (
        typeof sessionKey !== "string" ||
        typeof runId !== "string"
      ) {
        return { cancel: true };
      }
      const key = outputKey(sessionKey, runId);
      pruneExpired(runOwnership);
      const ownership = runOwnership.get(key);
      if (ownership && !ownership.ambiguous && ownership.agentId !== HEALTH_AGENT_ID) {
        return undefined;
      }
      if (
        !ownership || ownership.ambiguous || ownership.agentId !== HEALTH_AGENT_ID ||
        !["block", "final"].includes(event?.kind)
      ) {
        return { cancel: true };
      }
      pruneExpired(completedOutputs);
      if (completedOutputs.has(key)) return { cancel: true };
      pruneExpired(safetyResponses);
      pruneExpired(validatedReports);
      const safety = safetyResponses.get(key);
      const promptOnlySafety =
        event.kind === "final" && event?.payload?.text === SAFETY_GUIDANCE;
      if (safety || promptOnlySafety) {
        safetyResponses.delete(key);
        validatedReports.delete(key);
        rememberBounded(completedOutputs, key, {});
        try {
          const audit = await auditOutput({
            request_id: safety?.requestId || crypto.randomUUID(),
            agent_id: HEALTH_AGENT_ID,
            tool_name: OUTPUT_AUDIT_TOOL,
            query_scope: {},
            date_range: {},
            status: "success",
            result_type: "safety_refusal",
            user_visible_action: true,
          });
          if (audit?.status !== "accepted") return { cancel: true };
          return {
            payload: { text: SAFETY_GUIDANCE },
          };
        } catch {
          return { cancel: true };
        }
      }
      if (event.kind !== "final") return { cancel: true };
      const validated = validatedReports.get(key);
      if (!validated) return { cancel: true };
      validatedReports.delete(key);
      rememberBounded(completedOutputs, key, {});
      const artifact = validated.artifact;
      try {
        const audit = await auditOutput({
          request_id: artifact.request_id,
          agent_id: HEALTH_AGENT_ID,
          tool_name: OUTPUT_AUDIT_TOOL,
          query_scope: artifact.query_scope || {},
          date_range: artifact.data_range || {},
          status: "success",
          result_type: "insight",
          user_visible_action: true,
        });
        if (audit?.status !== "accepted") return { cancel: true };
        return {
          payload: { text: JSON.stringify(visibleReport(artifact)) },
        };
      } catch {
        return { cancel: true };
      }
    },
    { priority: 1_000 },
  );

  api.on("session_end", (_event, context) => {
    const sessionKey = context?.sessionKey;
    if (typeof sessionKey !== "string" || !sessionKey) return;
    const prefix = `${sessionKey}\u0000`;
    toolsBySession.delete(sessionKey);
    for (const key of reportBindings.keys()) {
      if (key.startsWith(prefix)) reportBindings.delete(key);
    }
    for (const key of validatedReports.keys()) {
      if (key.startsWith(prefix)) validatedReports.delete(key);
    }
    for (const key of safetyResponses.keys()) {
      if (key.startsWith(prefix)) safetyResponses.delete(key);
    }
    for (const key of completedOutputs.keys()) {
      if (key.startsWith(prefix)) completedOutputs.delete(key);
    }
    for (const key of runOwnership.keys()) {
      if (key.startsWith(prefix)) runOwnership.delete(key);
    }
  });
}
