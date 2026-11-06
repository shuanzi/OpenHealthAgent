const EVENT_PROGRESS_TTL_MS = 5 * 60_000;
const EVENT_PROGRESS_CAPACITY = 128;


function createDefaultEventProgress() {
  const entries = new Map();
  const prune = () => {
    const cutoff = Date.now() - EVENT_PROGRESS_TTL_MS;
    for (const [eventId, entry] of entries) {
      if (entry.createdAt < cutoff) entries.delete(eventId);
    }
  };
  return {
    get(eventId) {
      prune();
      return entries.get(eventId)?.value;
    },
    set(eventId, value) {
      prune();
      entries.delete(eventId);
      entries.set(eventId, { value, createdAt: Date.now() });
      while (entries.size > EVENT_PROGRESS_CAPACITY) {
        entries.delete(entries.keys().next().value);
      }
      return this;
    },
    delete(eventId) {
      return entries.delete(eventId);
    },
  };
}


const DEFAULT_EVENT_PROGRESS = createDefaultEventProgress();


const EVENT_TYPES = new Set([
  "health.daily.updated",
  "health.sleep.updated",
  "health.workout.created",
]);
const RAW_KEYS = new Set([
  "samples",
  "workouts",
  "sleep_segments",
  "raw_payload",
  "raw_sample_dump",
  "external_uuid",
]);
const EVENT_KEYS = new Set([
  "event_id",
  "event_type",
  "affected_dates",
  "changed_metrics",
  "context_url",
  "created_at",
]);

export function validateLightEvent(payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new Error("invalid webhook event payload");
  }
  for (const key of Object.keys(payload)) {
    if (RAW_KEYS.has(key)) throw new Error("forbidden raw health event payload");
    if (!EVENT_KEYS.has(key)) throw new Error("invalid webhook event field");
  }
  if (typeof payload.event_id !== "string" || !payload.event_id) {
    throw new Error("invalid event_id");
  }
  if (!EVENT_TYPES.has(payload.event_type)) throw new Error("unsupported event_type");
  if (!Array.isArray(payload.affected_dates) || !payload.affected_dates.every((item) => typeof item === "string")) {
    throw new Error("invalid affected_dates");
  }
  if (!Array.isArray(payload.changed_metrics) || !payload.changed_metrics.every((item) => typeof item === "string")) {
    throw new Error("invalid changed_metrics");
  }
  if (typeof payload.context_url !== "string" || !payload.context_url) {
    throw new Error("invalid context_url");
  }
  if (typeof payload.created_at !== "string" || !payload.created_at) {
    throw new Error("invalid created_at");
  }
  return payload;
}

export async function processEvent(
  event,
  tools,
  { requestId, progress = DEFAULT_EVENT_PROGRESS } = {},
) {
  validateLightEvent(event);
  requestId = requestId || `event:${event.event_id}`;
  let completed = progress.get(event.event_id);
  if (!completed) {
    const queryScope = {
      scope: "summary",
      purpose: "today_brief",
      metric: "core_metrics",
      granularity: "daily",
      days: 7,
    };
    const context = await tools.health_context_get({
      days: 7,
      scope: "summary",
      request_id: requestId,
      query_scope: queryScope,
    });
    const report = await tools.health_report_write({
      request_id: requestId,
      report_type: "today_brief",
    });
    completed = { report, requestId };
    progress.set(event.event_id, completed);
  }
  await tools.health_event_ack({
    event_id: event.event_id,
    consumer: "health-assistant",
    request_id: completed.requestId,
  });
  progress.delete(event.event_id);
  return completed.report;
}

export async function pullOnce(
  tools,
  {
    consumer = "health-assistant",
    limit = 10,
    shouldStop = () => false,
    requestId = crypto.randomUUID(),
    progress = DEFAULT_EVENT_PROGRESS,
  } = {},
) {
  const response = await tools.health_events_list({ consumer, limit, request_id: requestId });
  const events = Array.isArray(response?.events) ? response.events : [];
  const results = [];
  for (const event of events) {
    if (shouldStop()) break;
    try {
      const report = await processEvent(event, tools, {
        requestId: `event:${event.event_id}`,
        progress,
      });
      results.push({ event_id: event.event_id, status: "processed", report });
    } catch {
      results.push({ event_id: event.event_id, status: "failed" });
    }
  }
  return results;
}
