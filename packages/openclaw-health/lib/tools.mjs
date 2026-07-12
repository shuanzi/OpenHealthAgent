import { runAuditedTool } from "./guard.mjs";
import { buildTodayBrief } from "./today-brief.mjs";


export const LOCAL_MODEL_PROFILE = "ollama/qwen3.5:9b";

export function createHealthTools(client, { onValidatedReport } = {}) {
  const contexts = new Map();
  const contextAttempts = new Map();
  const rememberContext = (requestId, context) => {
    contexts.delete(requestId);
    contexts.set(requestId, context);
    if (contexts.size > 16) contexts.delete(contexts.keys().next().value);
  };
  const contextScope = (days, purpose = "interactive_context") => ({
    scope: "summary",
    purpose,
    metric: "core_metrics",
    granularity: "daily",
    days,
  });
  return {
    health_context_get: async (params = {}) => {
      const days = Number.isInteger(params.days) ? params.days : 7;
      const requestId = params.request_id || crypto.randomUUID();
      const normalized = {
        ...params,
        request_id: requestId,
        days,
        scope: "summary",
        query_scope: contextScope(
          days,
          params?.query_scope?.purpose === "today_brief"
            ? "today_brief"
            : "interactive_context",
        ),
      };
      contexts.delete(requestId);
      const attempt = Symbol(requestId);
      contextAttempts.delete(requestId);
      contextAttempts.set(requestId, attempt);
      while (contextAttempts.size > 16) {
        contextAttempts.delete(contextAttempts.keys().next().value);
      }
      try {
        const context = await runAuditedTool(
          "health_context_get",
          normalized,
          client,
          () => client.contextGet(normalized),
        );
        if (contextAttempts.get(requestId) === attempt) {
          contextAttempts.delete(requestId);
          rememberContext(requestId, context);
        }
        return context;
      } catch (error) {
        if (contextAttempts.get(requestId) === attempt) {
          contextAttempts.delete(requestId);
        }
        throw error;
      }
    },
    health_events_list: (params = {}) =>
      runAuditedTool("health_events_list", params, client, () => client.eventsList(params)),
    health_event_ack: (params = {}) =>
      runAuditedTool("health_event_ack", params, client, (requestId) =>
        client.eventAck({ ...params, request_id: params.request_id || requestId }),
      ),
    health_report_write: async (params = {}) => {
      const requestId = params.request_id || crypto.randomUUID();
      const context = contexts.get(requestId);
      const days = context?.period?.days;
      const queryScope = contextScope(days, "today_brief");
      const dataRange = {
        start_date: context?.period?.start_date,
        end_date: context?.period?.end_date,
      };
      const auditedParams = {
        ...params,
        request_id: requestId,
        query_scope: context ? queryScope : {},
        data_range: context ? dataRange : {},
      };
      let artifact;
      const result = await runAuditedTool(
        "health_report_write",
        auditedParams,
        client,
        () => {
          if (!context?.context_id) {
            throw new Error("health_report_write requires a prior aggregated context read for the same request_id");
          }
          artifact = {
            request_id: requestId,
            agent_id: "health-assistant",
            report_type: "today_brief",
            ...buildTodayBrief(context),
            data_range: dataRange,
            source_context_hash: context.context_id,
            model_profile: LOCAL_MODEL_PROFILE,
            query_scope: queryScope,
            used_summary_version: context.summary_version,
            data_quality: context.data_quality || {},
            context_id: context.context_id,
          };
          return client.reportWrite(artifact).then((response) => {
            if (!["written", "already_written"].includes(response?.status)) {
              throw new Error("health-server returned an invalid report status");
            }
            return response;
          });
        },
      );
      contexts.delete(requestId);
      contextAttempts.delete(requestId);
      if (result.status === "written" && typeof onValidatedReport === "function") {
        await onValidatedReport({
          ...artifact,
          report_id: result?.report_id,
        });
      }
      return result;
    },
  };
}
