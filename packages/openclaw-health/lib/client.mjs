const LOCAL_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]", "health-server"]);

export class HealthServerClient {
  constructor({ baseUrl, token, transportProfile, fetchImpl = globalThis.fetch }) {
    let parsed;
    try {
      parsed = new URL(baseUrl);
    } catch {
      throw new Error("health-server base URL must be valid and local");
    }
    if (transportProfile === "railway-private") {
      if (baseUrl !== "http://health-server.railway.internal:8787") {
        throw new Error("invalid private health-server origin");
      }
    } else if (transportProfile || parsed.username || parsed.password ||
               !["http:", "https:"].includes(parsed.protocol) || !LOCAL_HOSTS.has(parsed.hostname)) {
      throw new Error("health-server base URL must use a local trusted host");
    }
    if (typeof token !== "string" || !token.trim()) {
      throw new Error("OpenClaw token is required");
    }
    if (typeof fetchImpl !== "function") throw new Error("fetch implementation is required");
    this.baseUrl = parsed.origin;
    this.token = token;
    this.fetchImpl = fetchImpl;
  }

  async request(method, path, body) {
    const url = new URL(path, this.baseUrl);
    if (url.origin !== this.baseUrl) throw new Error("cross-origin health request rejected");
    const headers = {
      Accept: "application/json",
      "X-OpenClaw-Token": this.token,
    };
    const options = { method, headers, redirect: "error", signal: AbortSignal.timeout(10_000) };
    if (body !== undefined) {
      headers["Content-Type"] = "application/json";
      options.body = JSON.stringify(body);
    }
    const response = await this.fetchImpl(url, options);
    if (!response.ok) throw new Error(`health-server request failed with status ${response.status}`);
    return response.json();
  }

  contextGet({ days = 7, scope = "summary" } = {}) {
    const query = new URLSearchParams({ days: String(days), scope });
    return this.request("GET", `/api/v1/openclaw/context?${query}`);
  }

  eventsList({ consumer = "health-assistant", limit = 10 } = {}) {
    const query = new URLSearchParams({ consumer, limit: String(limit) });
    return this.request("GET", `/api/v1/openclaw/events?${query}`);
  }

  eventAck({ event_id, consumer = "health-assistant", request_id } = {}) {
    return this.request(
      "POST",
      `/api/v1/openclaw/events/${encodeURIComponent(event_id)}/ack`,
      { consumer, request_id },
    );
  }

  reportWrite(report) {
    return this.request("POST", "/api/v1/openclaw/reports", report);
  }

  audit(record) {
    return this.request("POST", "/api/v1/openclaw/audit", record);
  }
}

export function clientFromEnv(env = process.env) {
  return new HealthServerClient({
    baseUrl: env.HEALTH_SERVER_BASE_URL || "http://127.0.0.1:8787",
    token: env.HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN,
    transportProfile: env.HEALTH_SERVER_TRANSPORT_PROFILE,
  });
}
