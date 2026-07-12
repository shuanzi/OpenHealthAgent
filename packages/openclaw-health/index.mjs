import { definePluginEntry } from "openclaw/plugin-sdk/plugin-entry";

import { registerOpenClawHealthPlugin } from "./lib/plugin.mjs";

export default definePluginEntry({
  id: "openclaw-health",
  name: "OpenClaw Health",
  description: "Local-first audited health context and Today Brief tools",
  register: registerOpenClawHealthPlugin,
});
