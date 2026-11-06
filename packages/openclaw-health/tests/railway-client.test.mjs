import test from "node:test";
import assert from "node:assert/strict";
import { clientFromEnv, HealthServerClient } from "../lib/client.mjs";

const origin = "http://health-server.railway.internal:8787";
const env = { HEALTH_SERVER_TRANSPORT_PROFILE: "railway-private", HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN: "test" };

test("a Railway worker uses only its private origin", () => {
  assert.equal(clientFromEnv({ ...env, HEALTH_SERVER_BASE_URL: origin }).baseUrl, origin);
  for (const url of [undefined, origin + "/other", origin.replace("8787", "8080"),
                     origin.replace("//", "//user@"), "http://localhost:8787"]) {
    assert.throws(() => clientFromEnv({ ...env, HEALTH_SERVER_BASE_URL: url }));
  }
  assert.throws(() => new HealthServerClient({ baseUrl: origin, token: "test" }));
});

test("requests carrying worker credentials refuse redirects", async () => {
  const client = new HealthServerClient({baseUrl: "http://localhost:8787", token: "test",
    fetchImpl: async (_url, options) => {
      assert.equal(options.redirect, "error");
      return {ok: true, json: async () => ({})};
    }});
  await client.eventsList();
});
