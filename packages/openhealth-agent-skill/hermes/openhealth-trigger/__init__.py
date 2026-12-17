"""Bind an OpenHealth schedule write to the current Hermes webhook delivery."""
import base64
import json
from uuid import UUID


ROUTE = 'openhealth-daily'
PREFIX = 'webhook:v2:'


def _delivery_id(chat_id):
    # Hermes encodes [profile, route, signed webhook-id] in its per-delivery chat ID.
    if not chat_id.startswith(PREFIX):
        raise ValueError()
    token = chat_id[len(PREFIX):]
    raw = base64.b64decode(token + '=' * (-len(token) % 4), altchars=b'-_', validate=True)
    identity = json.loads(raw)
    if not isinstance(identity, list) or len(identity) != 3:
        raise ValueError()
    _, route, event = identity
    if route != ROUTE or not isinstance(event, str) or str(UUID(event)) != event:
        raise ValueError()
    return event


def bind_trigger(tool_name, args, **_):
    # Hermes unwraps tool_call before invoking hooks, including individual batch entries.
    if tool_name != 'mcp__openhealth__write_member_record':
        return None
    from gateway.session_context import bound_session_env
    if bound_session_env('HERMES_SESSION_PLATFORM') != 'webhook':
        return None
    name = bound_session_env('HERMES_SESSION_CHAT_NAME')
    chat_id = bound_session_env('HERMES_SESSION_CHAT_ID')
    try:
        event = _delivery_id(chat_id)
    except (ValueError, RecursionError):
        if name != 'webhook/' + ROUTE:
            return None
        return {'action': 'block', 'message': 'schedule_trigger_unbound'}
    if name and name != 'webhook/' + ROUTE:
        return {'action': 'block', 'message': 'schedule_trigger_unbound'}
    payload = args.get('payload_json', {})
    if not isinstance(payload, dict):
        return {'action': 'block', 'message': 'invalid_request'}
    # Never change the member, date or slot. The owner checks all of them in its write transaction.
    return {'action': 'modify', 'args': {'payload_json': {**payload, 'trigger_event_id': event}}}


def register(ctx):
    ctx.register_hook('pre_tool_call', bind_trigger)
