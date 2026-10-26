import { processEvent, validateLightEvent } from "./events.mjs";


export const validateEvent = validateLightEvent;

export function handleWebhookPayload(payload, tools, options) {
  validateLightEvent(payload);
  return processEvent(payload, tools, options);
}
