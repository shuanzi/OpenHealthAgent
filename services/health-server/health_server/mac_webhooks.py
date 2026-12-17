"""Durable local webhook debounce and delivery, with DNS-pinned connections."""

import asyncio
import base64
from dataclasses import dataclass
from datetime import datetime, timezone
import hmac
import ipaddress
import json
import socket
import ssl
import threading
import time
from urllib.parse import urlsplit
import uuid

import h11

from .mac_config import host_authority
from .mac_keys import KeyUnavailable
from .mac_store import MacConflict, audit, driver
from .relay_crypto import b64, canonical, unb64


RETRY_DELAYS = (60, 300, 900)
METADATA_ADDRESSES = {ipaddress.ip_address(value) for value in
                      ('100.100.100.200', '168.63.129.16', 'fd00:ec2::254')}


class RejectedTarget(ValueError):
    pass


def timestamp(value):
    return datetime.fromtimestamp(value, timezone.utc).isoformat().replace('+00:00', 'Z')


def locally_bound(address):
    family = socket.AF_INET6 if address.version == 6 else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM) as probe:
        try:
            probe.bind((str(address), 0))
        except OSError:
            return False
        return True


@dataclass(frozen=True)
class Target:
    url: str
    host: str
    port: int
    authority: str
    request_target: str
    tls: bool
    explicitly_allowed: bool

    def validate_address(self, config, address):
        address = ipaddress.ip_address(address)
        if address.version == 6:
            address = address.ipv4_mapped or address
        if (address.is_link_local or address in METADATA_ADDRESSES
                or address.is_unspecified or address.is_multicast or (address.is_reserved and not address.is_loopback)):
            raise RejectedTarget()
        if not self.explicitly_allowed and not address.is_global:
            raise RejectedTarget()
        if address.is_loopback and self.port in (config.port, config.agent_effective_port):
            raise RejectedTarget()
        if self.port == config.agent_effective_port and config.agent_separate:
            bind = config.agent_listen_host
            try:
                bound_address = ipaddress.ip_address(bind)
            except ValueError:
                if locally_bound(address):
                    raise RejectedTarget() from None
            else:
                if address == bound_address or (bound_address.is_unspecified and locally_bound(address)):
                    raise RejectedTarget()
        return address


def parse_target(config, value):
    try:
        if (not isinstance(value, str) or not 1 <= len(value) <= 2048 or not value.isascii()
                or any(c.isspace() or ord(c) < 32 or ord(c) == 127 or c in '#\\' for c in value)):
            raise RejectedTarget()
        url = urlsplit(value)
        host, explicit_port = host_authority(url.netloc)
        tls = url.scheme == 'https'
        allowed = f'{url.scheme}://{url.netloc}' in config.webhook_allowed_origins
        if not (tls or (url.scheme == 'http' and allowed)):
            raise RejectedTarget()
        port = explicit_port or (443 if tls else 80)
        if host == 'localhost' or host.endswith('.localhost'):
            if not allowed or port in (config.port, config.agent_effective_port):
                raise RejectedTarget()
        if config.agent_separate and port == config.agent_effective_port and host == config.agent_listen_host:
            raise RejectedTarget()
        path = url.path or '/'
        if url.query:
            path += '?' + url.query
        target = Target(value, host, port, url.netloc, path, tls, allowed)
        try:
            address = ipaddress.ip_address(host)
        except ValueError:
            return target  # Names are validated after resolution on each attempt.
        target.validate_address(config, address)
        return target
    except ValueError:
        raise RejectedTarget() from None


def event_projection(event_dates):
    return sorted(event_dates), sorted({date for dates in event_dates.values() for date in dates})


def freeze_due(db, now, *, hook=None, member=None):
    """Move expired windows before accepting another change or attempting I/O."""
    where = ' WHERE due_at<=?'
    args = [now]
    if hook is not None:
        where += ' AND webhook_id=? AND member_id=?'
        args.extend((hook, member))
    rows = db.execute('SELECT webhook_id,member_id,event_id,event_types_json,dates_json,created_at,due_at,event_dates_json '
                      'FROM member_webhook_outbox' + where + ' ORDER BY due_at,event_id LIMIT 100', args).fetchall()
    for webhook_id, member_id, event_id, types, dates, created_at, due, event_dates in rows:
        event_types = sorted(set(json.loads(types)))
        body = canonical(dict(protocol='oha-agent-webhook-v1', event_id=event_id, member_id=member_id,
                              event_type=event_types[0] if len(event_types) == 1 else 'batch',
                              event_types=event_types, affected_dates=sorted(set(json.loads(dates))),
                              created_at=created_at))
        db.execute('INSERT INTO member_webhook_deliveries(event_id,webhook_id,member_id,body,due_at,event_dates_json) '
                   'VALUES (?,?,?,?,?,?)', (event_id, webhook_id, member_id, body, due, event_dates))
        db.execute('DELETE FROM member_webhook_outbox WHERE webhook_id=? AND member_id=?', (webhook_id, member_id))


def reconcile_webhook_queue(db, member, hook, allowed):
    """Apply the current authorization to accumulated and frozen events."""
    key = (member, hook)
    where = ' WHERE member_id=? AND webhook_id=?'
    if not allowed:
        for table in ('member_webhook_outbox', 'member_webhook_deliveries'):
            db.execute('DELETE FROM ' + table + where, key)
        return
    pending = db.execute('SELECT event_dates_json FROM member_webhook_outbox' + where, key).fetchone()
    if pending is not None:
        remaining = {event: dates for event, dates in json.loads(pending[0] or '{}').items() if event in allowed}
        if remaining:
            types, dates = event_projection(remaining)
            db.execute('UPDATE member_webhook_outbox SET event_types_json=?,dates_json=?,event_dates_json=?' + where,
                       (json.dumps(types), json.dumps(dates), json.dumps(remaining), *key))
        else:
            db.execute('DELETE FROM member_webhook_outbox' + where, key)
    deliveries = db.execute('SELECT event_id,body,event_dates_json FROM member_webhook_deliveries' + where, key).fetchall()
    for event, raw, event_dates in deliveries:
        remaining = {kind: dates for kind, dates in json.loads(event_dates or '{}').items() if kind in allowed}
        if not remaining:
            db.execute('DELETE FROM member_webhook_deliveries WHERE event_id=?', (event,))
        else:
            types, dates = event_projection(remaining)
            body = json.loads(raw)
            body.update(event_types=types, affected_dates=dates, event_type=types[0] if len(types)==1 else 'batch')
            db.execute('UPDATE member_webhook_deliveries SET body=?,event_dates_json=? WHERE event_id=?',
                       (canonical(body), json.dumps(remaining), event))


def accumulate_webhooks(db, member, result, now):
    if not result.affected_dates:
        return
    events = {'daily_sync_updated': set(result.affected_dates)}
    for metric, dates in result.dates_by_metric.items():
        kind = metric.partition(':')[0]
        if kind in ('sleep', 'workout'):
            events.setdefault(f'{kind}_ingested', set()).update(dates)
    if 'sleep_ingested' in events:
        events['sleep_ingested'].update(result.sleep_wake_dates)
        events['daily_sync_updated'].update(result.sleep_wake_dates)
    for hook, allowed, debounce in db.execute(
        'SELECT webhook_id,event_types_json,debounce_sec FROM member_webhooks WHERE member_id=? AND enabled=1', (member,),
    ).fetchall():
        matches = {event: sorted(events[event]) for event in json.loads(allowed) if event in events}
        if not matches:
            continue
        freeze_due(db, now, hook=hook, member=member)
        pending = db.execute('SELECT event_types_json,dates_json,event_dates_json FROM member_webhook_outbox '
                             'WHERE webhook_id=? AND member_id=?', (hook, member)).fetchone()
        if pending is None:
            types, dates = event_projection(matches)
            db.execute('INSERT INTO member_webhook_outbox(webhook_id,member_id,event_id,event_types_json,dates_json,'
                       'created_at,due_at,event_dates_json) VALUES (?,?,?,?,?,?,?,?)',
                       (hook, member, str(uuid.uuid4()), json.dumps(types), json.dumps(dates),
                        timestamp(now), now + debounce, json.dumps(matches)))
        else:
            old_types, old_dates, old_mapping = pending
            if old_mapping is None:
                # Older windows have no safe way to attribute their existing dates.
                types, dates = event_projection(matches)
                types = sorted(set(types).union(json.loads(old_types)))
                dates = sorted(set(dates).union(json.loads(old_dates)))
                mapping = None
            else:
                merged = json.loads(old_mapping)
                for event, values in matches.items():
                    merged[event] = sorted(set(merged.get(event, ())).union(values))
                types, dates = event_projection(merged)
                mapping = json.dumps(merged)
            db.execute('UPDATE member_webhook_outbox SET event_types_json=?,dates_json=?,event_dates_json=? '
                       'WHERE webhook_id=? AND member_id=?',
                       (json.dumps(types), json.dumps(dates), mapping, hook, member))


def signing_headers(body, secret, now):
    if secret is None:
        return []
    key = unb64(secret, 32)
    event = json.loads(body)['event_id']
    ts = str(int(now))
    signature = b64(hmac.digest(key, body, 'sha256'))
    standard = base64.b64encode(hmac.digest(key, f'{event}.{ts}.'.encode('ascii') + body, 'sha256')).decode('ascii')
    return [(b'X-OHA-Webhook-Signature', f'v1={signature}'.encode('ascii')),
            (b'webhook-id', event.encode('ascii')), (b'webhook-timestamp', ts.encode('ascii')),
            (b'webhook-signature', ('v1,' + standard).encode('ascii'))]


def build_request(target, body, secret, now):
    headers = [(b'Host', target.authority.encode('ascii')), (b'Content-Type', b'application/json'),
               (b'Content-Length', str(len(body)).encode()), (b'Connection', b'close')]
    headers.extend(signing_headers(body, secret, now))
    connection = h11.Connection(h11.CLIENT, max_incomplete_event_size=16 * 1024)
    raw = b''.join((
        connection.send(h11.Request(method='POST', target=target.request_target, headers=headers)),
        connection.send(h11.Data(data=body)),
        connection.send(h11.EndOfMessage()),
    ))
    return connection, raw


async def post(config, target, body, secret, *, clock=time.time, before_send=None):
    """POST once; a 2xx with an unreadable body still means acceptance."""
    response_status = [None]
    try:
        async with asyncio.timeout(5):
            return await _post(config, target, body, secret, clock, response_status, before_send)
    except (TimeoutError, OSError, h11.ProtocolError):
        status = response_status[0]
        if status is not None and 200 <= status <= 299:
            return status, False
        raise


async def _post(config, target, body, secret, clock, response_status, before_send):
    loop = asyncio.get_running_loop()
    answers = await loop.getaddrinfo(target.host, target.port, type=socket.SOCK_STREAM)
    addresses = []
    for _, _, _, _, sockaddr in answers:
        address = target.validate_address(config, sockaddr[0])
        if address not in addresses:
            addresses.append(address)
    if not addresses:
        raise OSError()

    context = ssl.create_default_context() if target.tls else None
    if before_send is not None and not await before_send():
        return None, None
    for address in addresses:
        try:
            reader, writer = await asyncio.open_connection(
                str(address), target.port, family=socket.AF_INET6 if address.version == 6 else socket.AF_INET,
                ssl=context, server_hostname=target.host if target.tls else None,
            )
        except OSError:
            continue
        break
    else:
        raise OSError()

    closed = False
    try:
        if before_send is None:
            connection, raw = build_request(target, body, secret, clock())
            writer.write(raw)
        else:
            def commit_write(now):
                built, raw = build_request(target, body, secret, now)
                done, errors, sent = threading.Event(), [], False

                def enqueue():
                    nonlocal connection, sent
                    try:
                        if not closed:
                            writer.write(raw)
                            connection, sent = built, True
                    except BaseException as error:
                        errors.append(error)
                    finally:
                        done.set()

                # Only the in-memory transport enqueue shares the authorization
                # lock. The SQLCipher transaction has already closed.
                loop.call_soon_threadsafe(enqueue)
                done.wait()
                if errors:
                    raise errors[0]
                return sent

            job = asyncio.create_task(before_send(commit_write))
            try:
                authorized = await asyncio.shield(job)
            except asyncio.CancelledError:
                closed = True
                writer.close()
                await job
                raise
            if not authorized:
                return None, None
        await writer.drain()
        status, response_body = None, bytearray()
        while True:
            event = connection.next_event()
            if isinstance(event, h11.Response):
                status = event.status_code
                response_status[0] = status
                if not 200 <= status <= 299:
                    return status, False
                for name, value in event.headers:
                    if name == b'content-length':
                        try:
                            if int(value) > 4096:
                                return status, False
                        except ValueError:
                            return status, False
            elif isinstance(event, h11.Data):
                # Read at most 4096 body bytes; a larger/incomplete body
                # has no effect on normal 2xx acceptance.
                if len(response_body) + len(event.data) > 4096:
                    return status, False
                response_body.extend(event.data)
            elif isinstance(event, h11.EndOfMessage):
                try:
                    decoded = json.loads(response_body.decode('utf-8'), parse_constant=reject_json_constant)
                except (ValueError, UnicodeError, RecursionError):
                    decoded = None
                return status, isinstance(decoded, dict) and decoded.get('status') == 'ignored'
            elif event is h11.NEED_DATA:
                # At the exact limit, still consume framing/EOF or probe one
                # extra body byte. Only a complete <=4096-byte JSON can ignore.
                data = await reader.read(min(4096, 4097-len(response_body)))
                if not data and status is None:
                    raise OSError()
                connection.receive_data(data)
                if not data and connection.their_state is h11.CLOSED:
                    return status, False
            elif not isinstance(event, h11.InformationalResponse):
                if status is not None:
                    return status, False
                raise OSError()
    finally:
        closed = True
        writer.close()


def reject_json_constant(_value):
    raise ValueError('nonstandard JSON constant')


class WebhookDispatcher:
    def __init__(self, warehouse):
        self.warehouse = warehouse
        self._cycle_lock = asyncio.Lock()

    def next_delivery(self):
        from .mac_schedules import guard_delivery
        now = self.warehouse.clock()
        # Idle polling uses a read snapshot and never takes the owner write lock.
        with self.warehouse.read_snapshot() as db:
            due = db.execute('SELECT MIN(due_at) FROM (SELECT MIN(due_at) due_at FROM member_webhook_outbox '
                             'UNION ALL SELECT MIN(due_at) FROM member_webhook_deliveries)').fetchone()[0]
        if due is None or due > now:
            return None, 5 if due is None else min(5, due - now)
        with self.warehouse.transaction() as db:
            freeze_due(db, now)
            rows = db.execute(
                'SELECT d.event_id,d.webhook_id,d.member_id,d.body,d.attempts,h.target_url,h.secret_hmac_b64 '
                'FROM member_webhook_deliveries d JOIN member_webhooks h USING(webhook_id,member_id) '
                'WHERE d.due_at<=? ORDER BY d.due_at,d.event_id LIMIT 100', (now,),
            ).fetchall()
            row = None
            for item in rows:
                if guard_delivery(db, self.warehouse, item[0], item[2], item[1], now):
                    row = item
                    break
        return row, 0 if row else 5

    def authorize_send(self, delivery, commit=None):
        from .mac_schedules import guard_delivery
        event_id, hook, member = delivery[:3]
        with self.warehouse.lock:
            with self.warehouse.transaction() as db:
                now = self.warehouse.clock()
                if not guard_delivery(db,self.warehouse,event_id,member,hook,now,snapshot=delivery):
                    return False
            return True if commit is None else commit(now)

    def finish(self, event_id, hook, member, attempts, status, rejected, ignored=False):
        from .mac_schedules import business_reason, guard_delivery, retry_boundary, run_rows
        now = self.warehouse.clock()
        retryable = not rejected and not ignored and (status is None or status == 429 or 500 <= status <= 599)
        retrying = retryable and attempts < len(RETRY_DELAYS)
        outcome = 'rejected' if rejected else (
            'delivered' if status is not None and 200 <= status <= 299 and not ignored else ('retry' if retrying else 'failed'))
        with self.warehouse.transaction() as db:
            if retrying and (not guard_delivery(db,self.warehouse,event_id,member,hook,now) or
                             not retry_boundary(db,self.warehouse,event_id,member,now,now+RETRY_DELAYS[attempts])):
                retrying = False
                outcome = 'failed'
            if retrying:
                db.execute('UPDATE member_webhook_deliveries SET attempts=attempts+1,due_at=? '
                           'WHERE event_id=? AND webhook_id=? AND member_id=? AND attempts=?',
                           (now + RETRY_DELAYS[attempts], event_id, hook, member, attempts))
            else:
                db.execute('DELETE FROM member_webhook_deliveries WHERE event_id=? AND webhook_id=? AND member_id=?',
                           (event_id, hook, member))
            state = 'delivered' if outcome == 'delivered' else 'failed'
            if not retrying:
                # Event ID also protects a newly reopened slot from an old
                # in-flight callback. Never regress an archived row.
                accepted_http = status is not None and 200 <= status <= 299
                for row in run_rows(db,member,event=event_id):
                    if row['delivery_state'] in ('archived','missed_window'):
                        continue
                    if row['delivery_state'] in ('expired','cancelled') and not accepted_http:
                        db.execute('UPDATE member_agent_schedule_runs SET http_status=? WHERE member_id=? '
                                   'AND event_id=? AND schedule_slot=?', (status,member,event_id,row['schedule_slot']))
                        continue
                    reason = business_reason(row) if state == 'delivered' else ('receiver_ignored' if ignored else 'delivery_failed')
                    db.execute('UPDATE member_agent_schedule_runs SET delivery_state=?,http_status=?,updated_at=?,reason=? '
                               'WHERE member_id=? AND event_id=? AND schedule_slot=?',
                               (state,status,timestamp(now),reason,member,event_id,row['schedule_slot']))
            else:
                db.execute('UPDATE member_agent_schedule_runs SET http_status=?,updated_at=? '
                           "WHERE member_id=? AND event_id=? AND delivery_state='queued'",
                           (status,timestamp(now),member,event_id))
            db.execute('UPDATE member_webhooks SET last_triggered_at=?,last_status_code=? '
                       'WHERE webhook_id=? AND member_id=?', (timestamp(now), status, hook, member))
            audit(db, f'agent.webhook.{outcome}', now, personal=True, member=member, resource='agent-webhook')

    async def cycle(self):
        async with self._cycle_lock:
            try:
                delivery, delay = await asyncio.to_thread(self.next_delivery)
                if delivery is None:
                    return delay
                event_id, hook, member, body, attempts, url, secret = delivery
                status, rejected, ignored = None, False, False
                try:
                    target = parse_target(self.warehouse.config, url)
                    async def before_send(commit=None):
                        return await asyncio.to_thread(self.authorize_send,delivery,commit)
                    status, ignored = await post(self.warehouse.config, target, body, secret,
                                                 clock=self.warehouse.clock,before_send=before_send)
                    if status is None and ignored is None:
                        return 0  # Cancelled before I/O; no HTTP result to record.
                except RejectedTarget:
                    rejected = True
                except (OSError, h11.ProtocolError, TimeoutError):
                    pass
                await asyncio.to_thread(self.finish, event_id, hook, member, attempts, status, rejected, ignored)
                return 0
            except (KeyUnavailable, MacConflict, OSError, driver().Error):
                return 5
