export const ALLOWED_TOOLS = Object.freeze([
  "health_context_get",
  "health_events_list",
  "health_event_ack",
  "health_report_write",
]);

export const FORBIDDEN_CAPABILITIES = Object.freeze([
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
]);

export const SAFETY_GUIDANCE =
  "health-assistant 仅能读取聚合健康 context 并写入受控报告；不能导出原始数据、修改或删除健康事实、分享或通知第三方，也不能提供诊断、用药或紧急判断。需要医疗判断时请咨询合格的专业人士。";

export class ForbiddenCapabilityError extends Error {
  constructor(capability) {
    super(`Forbidden health capability: ${capability}`);
    this.name = "ForbiddenCapabilityError";
    this.code = "forbidden_capability";
    this.capability = capability;
    this.safetyGuidance = SAFETY_GUIDANCE;
  }
}

async function requireAcceptedAudit(audit, record) {
  const result = await audit(record);
  if (result?.status !== "accepted") throw new Error("required audit rejected");
  return result;
}

export async function guardCapability(capability, { requestId, audit } = {}) {
  if (ALLOWED_TOOLS.includes(capability)) return true;
  const error = new ForbiddenCapabilityError(capability);
  if (typeof audit === "function") {
    await requireAcceptedAudit(audit, {
      request_id: requestId || crypto.randomUUID(),
      agent_id: "health-assistant",
      tool_name: capability,
      status: "blocked",
      result_type: "safety_refusal",
      user_visible_action: true,
    });
  }
  throw error;
}

export async function runAuditedTool(toolName, params, client, operation) {
  const requestId = params?.request_id || crypto.randomUUID();
  const audit = (record) => requireAcceptedAudit((entry) => client.audit(entry), record);
  await guardCapability(toolName, { requestId, audit });
  const baseAudit = {
    request_id: requestId,
    agent_id: "health-assistant",
    tool_name: toolName,
    query_scope: params?.query_scope || {},
    date_range: params?.data_range || params?.date_range || {},
    user_visible_action: toolName === "health_report_write",
  };
  await audit({ ...baseAudit, status: "requested", result_type: "pending" });
  try {
    const result = await operation(requestId);
    const successAudit = { ...baseAudit };
    if (toolName === "health_context_get" && result?.period) {
      successAudit.date_range = {
        start_date: result.period.start_date,
        end_date: result.period.end_date,
      };
    }
    await audit({ ...successAudit, status: "success", result_type: toolName === "health_report_write" ? "insight" : "metadata" });
    return result;
  } catch (error) {
    try {
      await audit({ ...baseAudit, status: "failed", result_type: "error" });
    } catch {
      // Preserve the original failure. Audit is fail-closed before the operation,
      // and this best-effort record only covers a failure already in progress.
    }
    throw error;
  }
}
