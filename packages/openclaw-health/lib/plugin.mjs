import { clientFromEnv } from "./client.mjs";
import { ALLOWED_TOOLS, SAFETY_GUIDANCE, guardCapability } from "./guard.mjs";
import { LOCAL_MODEL_PROFILE, createHealthTools } from "./tools.mjs";


export const HEALTH_AGENT_ID = "health-assistant";
export const HEALTH_MODEL_REF = LOCAL_MODEL_PROFILE;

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

export function registerOpenClawHealthPlugin(api, { clientFactory = clientFromEnv } = {}) {
  const toolsBySession = new Map();
  const toolsFor = (context) => {
    const sessionKey = context.sessionKey;
    let tools = toolsBySession.get(sessionKey);
    if (!tools) {
      tools = createHealthTools(clientFactory());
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

  api.on(
    "before_tool_call",
    async (event, context) => {
      if (context?.agentId !== HEALTH_AGENT_ID || ALLOWED_TOOLS.includes(event.toolName)) {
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
          audit: (record) => clientFactory().audit(record),
        });
      } catch (error) {
        return {
          block: true,
          blockReason: error?.safetyGuidance || SAFETY_GUIDANCE,
        };
      }
      return { block: true, blockReason: SAFETY_GUIDANCE };
    },
    { priority: 1_000 },
  );
}
