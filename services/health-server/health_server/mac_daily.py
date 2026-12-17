"""Device-scoped daily grants and durable ciphertext publication in the owner DB."""
import hashlib
import hmac
import json
import threading
import uuid
from datetime import datetime
from zoneinfo import ZoneInfo

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from .database import utc_now_iso
from .mac_http import HTTPUnavailable, exchange
from .mac_keys import KeyUnavailable
from .mac_relay import RelayClient, RelayUnavailable
from .mac_store import MacConflict, audit, driver
from .relay_crypto import ProtocolError, b64, canonical, decode_canonical, decode_object, unb64, valid_uuid

ADMIN_DOMAIN = b'OHA-DAILY-ADMIN-v1\n'
DEVICE_DOMAIN = b'OHA-DAILY-DEVICE-v1\n'
RESPONSE_FIELDS = {'protocol', 'grant_id', 'offer_sha256', 'device_id', 'pairing_epoch',
                   'device_signing_key_id', 'daily_recipient_key_id', 'daily_recipient_public', 'scope', 'proof'}


def uid():
    return str(uuid.uuid4())


def ensure_schema(db):
    # Runs only during the owner's existing exclusive, keyed schema transaction.
    db.execute('CREATE TABLE IF NOT EXISTS mac_daily_grants ('
               'grant_id TEXT PRIMARY KEY, member_id TEXT NOT NULL, device_id TEXT NOT NULL, '
               'epoch TEXT NOT NULL, state TEXT NOT NULL, version INTEGER NOT NULL, body BLOB NOT NULL)')
    db.execute('CREATE INDEX IF NOT EXISTS mac_daily_device ON mac_daily_grants(device_id,epoch)')
    db.execute('CREATE TABLE IF NOT EXISTS mac_daily_dirty ('
               'member_id TEXT PRIMARY KEY, version INTEGER NOT NULL, changed_at INTEGER NOT NULL)')
    db.execute('CREATE TABLE IF NOT EXISTS mac_daily_ops ('
               'request_id TEXT PRIMARY KEY, grant_id TEXT NOT NULL, command BLOB NOT NULL, '
               'next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0)')


def mark_dirty(db, member, now):
    db.execute('INSERT INTO mac_daily_dirty VALUES (?,1,?) ON CONFLICT(member_id) '
               'DO UPDATE SET version=version+1,changed_at=excluded.changed_at', (member, int(now)))


def scope_subset(value, allowed):
    from .relay_daily_crypto import validate_scope
    validate_scope(value)
    return (set(value['groups']) <= set(allowed['groups']) and value['days'] <= allowed['days']
            and (not value['briefs'] or allowed['briefs'])
            and (value['hide_scores'] or not allowed['hide_scores']))


def _load(db, grant):
    row = db.execute('SELECT member_id,device_id,epoch,state,version,body FROM mac_daily_grants '
                     'WHERE grant_id=?', (valid_uuid(grant),)).fetchone()
    if row is None:
        raise MacConflict()
    return (*row[:5], json.loads(row[5]))


def _save(db, grant, member, device, epoch, state, version, body):
    db.execute('INSERT INTO mac_daily_grants VALUES (?,?,?,?,?,?,?) ON CONFLICT(grant_id) '
               'DO UPDATE SET state=excluded.state,version=excluded.version,body=excluded.body',
               (grant, member, device, epoch, state, version, canonical(body)))


def _version(db, member):
    row = db.execute('SELECT version FROM mac_daily_dirty WHERE member_id=?', (member,)).fetchone()
    return row[0] if row else 0


def make_offer(w, member, device, epoch, expires, scope):
    from .relay_daily_crypto import validate_scope
    validate_scope(scope)
    key = uid()
    w.keys.create('daily_signing', key)
    return dict(protocol='oha-daily-offer-v1', grant_id=uid(), expires_at=expires,
                relay_origin=w.config.relay_origin, warehouse_id=w.config.warehouse_id, member_id=member,
                device_id=device, pairing_epoch=epoch, daily_signing_key_id=key,
                daily_signing_public=b64(w.keys.public('daily_signing', key)), scope=scope)


def validate_pairing_scope(scope):
    from .relay_daily_crypto import GROUPS, validate_scope
    validate_scope(scope)
    if scope['briefs'] and (set(scope['groups']) != GROUPS or scope['hide_scores']):
        raise ProtocolError('invalid combined briefing scope')


def verify_consent(offer, response, pairing, now):
    from .mac_family_admin import AdminError
    if not isinstance(response, dict) or set(response) != RESPONSE_FIELDS:
        raise AdminError(400)
    grant, device, epoch = offer['grant_id'], offer['device_id'], offer['pairing_epoch']
    digest = hashlib.sha256(canonical(response)).hexdigest()
    data = {'offer': offer}
    if (offer['expires_at'] <= now or response['protocol'] != 'oha-daily-response-v1'
            or response['grant_id'] != grant or response['device_id'] != device
            or response['pairing_epoch'] != epoch
            or response['device_signing_key_id'] != pairing.device_signing_key_id
            or response['offer_sha256'] != hashlib.sha256(canonical(offer)).hexdigest()
            or not scope_subset(response['scope'], offer['scope'])):
        raise AdminError(400)
    recipient = unb64(response['daily_recipient_public'], 32)
    valid_uuid(response['daily_recipient_key_id'])
    if recipient in (pairing.device_public, pairing.recipient_public, pairing.receipt_public,
                     unb64(offer['daily_signing_public'])) or response['daily_recipient_key_id'] in (
                         pairing.device_signing_key_id, pairing.recipient_key_id, pairing.receipt_key_id,
                         offer['daily_signing_key_id']):
        raise AdminError(400)
    # Reject invalid low-order X25519 encodings before persisting permission.
    try:
        x25519.X25519PrivateKey.generate().exchange(x25519.X25519PublicKey.from_public_bytes(recipient))
    except ValueError:
        raise AdminError(400) from None
    unsigned = {k: v for k, v in response.items() if k != 'proof'}
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(pairing.device_public).verify(
            unb64(response['proof'], 64), DEVICE_DOMAIN + canonical(unsigned))
    except (ValueError, InvalidSignature):
        raise AdminError(400) from None
    data.update(scope=response['scope'], recipient_public=response['daily_recipient_public'],
                recipient_key_id=response['daily_recipient_key_id'], response_digest=digest)
    return data


def pairing_consent(invite, encoded, pairing, now):
    # The outer proof has already authenticated this signing key and the complete choice.
    if encoded == '':
        return None
    offer = dict(protocol='oha-daily-offer-v1', **invite['daily_offer'],
                 **{k: invite[k] for k in ('warehouse_id', 'member_id', 'device_id', 'pairing_epoch',
                                           'relay_origin', 'expires_at')})
    if (offer['daily_signing_key_id'] in (pairing.device_signing_key_id, pairing.receipt_key_id, pairing.recipient_key_id)
            or unb64(offer['daily_signing_public'], 32) in (pairing.device_public, pairing.receipt_public, pairing.recipient_public)):
        raise ProtocolError('invalid daily signing key')
    response = decode_canonical(unb64(encoded), 2048)
    validate_pairing_scope(response.get('scope'))
    return verify_consent(offer, response, pairing, now)


def stage_pairing(db, data):
    offer = data['offer']
    _save(db, offer['grant_id'], offer['member_id'], offer['device_id'], offer['pairing_epoch'], 'pairing', 1, data)


def activate_pairing(db, member, device, epoch, now):
    row = db.execute("SELECT body FROM mac_daily_grants WHERE member_id=? AND device_id=? AND epoch=? "
                     "AND state='pairing'", (member, device, epoch)).fetchone()
    if row:
        _enable(db, json.loads(row[0]), now)


def _enable(db, data, now):
    offer = data['offer']
    member, grant = offer['member_id'], offer['grant_id']
    device, epoch = offer['device_id'], offer['pairing_epoch']
    command = dict(action='enable', request_id=uid(), device_id=device, pairing_epoch=epoch,
        grant_id=grant, policy_version=1, daily_signing_key_id=offer['daily_signing_key_id'],
        daily_signing_public=offer['daily_signing_public'], daily_recipient_key_id=data['recipient_key_id'])
    _save(db, grant, member, device, epoch, 'pending', 1, data)
    return _queue(db, member, grant, command, 'confirm', now)


def _queue(db, member, grant, command, action, now):
    db.execute('INSERT INTO mac_daily_ops(request_id,grant_id,command) VALUES (?,?,?)',
               (command['request_id'], grant, canonical(command)))
    mark_dirty(db, member, now)
    audit(db, 'daily.' + action + '.pending', now, personal=True, member=member)
    return 202, dict(grant_id=grant, status='pending')


def stage_revoke(db, grant, now):
    member, device, epoch, state, version, body = _load(db, grant)
    if state == 'pairing':
        # No daily command has left the Mac yet.
        _save(db, grant, member, device, epoch, 'revoked', version, body)
        return
    if state in ('revoked', 'revoking'):
        return
    version += 1
    command = dict(action='revoke', request_id=uid(), device_id=device, pairing_epoch=epoch,
                   grant_id=grant, policy_version=version)
    # A delayed enable/restrict request must never replace the newer local intent.
    db.execute('DELETE FROM mac_daily_ops WHERE grant_id=?', (grant,))
    db.execute('INSERT INTO mac_daily_ops(request_id,grant_id,command) VALUES (?,?,?)',
               (command['request_id'], grant, canonical(command)))
    for name in ('pending', 'current', 'history'):
        body.pop(name, None)
    _save(db, grant, member, device, epoch, 'revoking', version, body)


def revoke_device(db, device, epoch, now):
    for (grant,) in db.execute("SELECT grant_id FROM mac_daily_grants WHERE device_id=? AND epoch=? "
                              "AND state NOT IN ('revoked','revoking')", (device, epoch)).fetchall():
        stage_revoke(db, grant, now)


class DailyAdminClient:
    def __init__(self, warehouse):
        self.warehouse = warehouse

    def request(self, command):
        w = self.warehouse
        key = w.config.key_ids['admin']
        w.credential('admin')
        obj = command | dict(protocol='oha-daily-admin-v1', warehouse_id=w.config.warehouse_id,
                             issued_at=int(w.clock()), nonce=uid())
        raw = canonical(obj)
        signature = w.keys.sign_admin(key, ADMIN_DOMAIN + raw)
        try:
            status, response, _ = exchange(w.config.relay_origin + '/relay/v1/admin/daily', 'POST',
                {'Content-Type': 'application/json', 'X-OHA-Admin-Key-Id': key,
                 'X-OHA-Admin-Signature': b64(signature)}, raw, deadline=3)
            if status != 200:
                raise RelayUnavailable(status)
            value = decode_object(response, 8192)
            expected = {k: obj[k] for k in ('request_id', 'warehouse_id', 'device_id', 'pairing_epoch',
                                           'grant_id', 'policy_version')}
            if set(value) != set(expected) | {'status'} or any(type(value[k]) is not type(v) or value[k] != v for k, v in expected.items()):
                raise RelayUnavailable()
            if value['status'] not in ('active', 'revoked'):
                raise RelayUnavailable()
            return value
        except (HTTPUnavailable, OSError, ProtocolError, ValueError, TypeError):
            raise RelayUnavailable() from None


class MacDailyAdmin:
    def __init__(self, warehouse, client=None):
        self.warehouse = warehouse
        self.client = client or DailyAdminClient(warehouse)
        self.lock = threading.RLock()

    def dispatch(self, token, action, body):
        from .mac_family_admin import AdminError, fields
        w = self.warehouse
        with self.lock, w.transaction() as db:
            w.authorize_desktop_admin(db, token)
            now = int(w.clock())
            if action == 'offers':
                fields(body, {'device_id', 'pairing_epoch', 'scope'})
                device, epoch = valid_uuid(body['device_id']), valid_uuid(body['pairing_epoch'])
                pairing = w.pairing(db, device, epoch)
                member = w.pairing_member(db, device, epoch)
                # An expired unanswered offer may be replaced, never a live grant.
                for grant, state, raw in db.execute('SELECT grant_id,state,body FROM mac_daily_grants '
                                                   'WHERE device_id=? AND epoch=?', (device, epoch)).fetchall():
                    old = json.loads(raw)
                    if state == 'offered' and old['offer']['expires_at'] <= now:
                        db.execute("UPDATE mac_daily_grants SET state='revoked' WHERE grant_id=?", (grant,))
                    elif state != 'revoked':
                        raise AdminError(409)
                offer = make_offer(w, member, device, epoch, now + 600, body['scope'])
                grant = offer['grant_id']
                if unb64(offer['daily_signing_public']) in (pairing.device_public, pairing.receipt_public, pairing.recipient_public):
                    raise MacConflict()
                _save(db, grant, member, device, epoch, 'offered', 1, {'offer': offer})
                audit(db, 'daily.offer', now, personal=True, member=member)
                return 201, {'offer': offer}
            if action == 'status':
                fields(body, {'device_id', 'pairing_epoch'})
                device, epoch = valid_uuid(body['device_id']), valid_uuid(body['pairing_epoch'])
                w.pairing(db, device, epoch)
                rows = db.execute('SELECT grant_id,state,version,body FROM mac_daily_grants '
                                  'WHERE device_id=? AND epoch=? ORDER BY rowid DESC LIMIT 1', (device, epoch)).fetchall()
                if not rows:
                    return 200, {'status': 'disabled', 'grant_id': None, 'policy_version': None, 'scope': None, 'offer': None}
                grant, state, version, raw = rows[0]
                data = json.loads(raw)
                return 200, dict(status=state, grant_id=grant, policy_version=version,
                                 scope=data.get('scope', data['offer']['scope']),
                                 offer=data['offer'] if state == 'offered' else None,
                                 publication=dict(state='failed' if data.get('publish_error') else 'ready' if data.get('published_at') else 'waiting',
                                                  error=data.get('publish_error'), published_at=data.get('published_at')))
            fields(body, {'grant_id', 'response', 'confirmation_code'} if action == 'confirm'
                   else {'grant_id', 'scope'} if action == 'restrict' else {'grant_id'})
            grant = valid_uuid(body['grant_id'])
            member, device, epoch, state, version, data = _load(db, grant)
            pairing = w.pairing(db, device, epoch)
            if w.pairing_member(db, device, epoch) != member:
                raise MacConflict()
            if action == 'confirm':
                response = body['response']
                if not isinstance(response, dict) or set(response) != RESPONSE_FIELDS:
                    raise AdminError(400)
                raw = canonical(response)
                code = f"{int.from_bytes(hashlib.sha256(raw).digest()[:8], 'big') % 1000000:06d}"
                if not isinstance(body['confirmation_code'], str) or not hmac.compare_digest(code, body['confirmation_code']):
                    raise AdminError(400)
                digest = hashlib.sha256(raw).hexdigest()
                if state != 'offered':
                    if state in ('pending', 'active') and data.get('response_digest') == digest:
                        return 202 if state == 'pending' else 200, dict(grant_id=grant, status=state)
                    raise AdminError(409)
                data = verify_consent(data['offer'], response, pairing, now)
                return _enable(db, data, now)
            elif action == 'restrict':
                if state != 'active' or not scope_subset(body['scope'], data['scope']):
                    raise AdminError(409)
                if body['scope'] == data['scope']:
                    return 200, dict(grant_id=grant, status='active')
                version += 1
                data['scope'] = body['scope']
                for name in ('pending', 'current', 'history'):
                    data.pop(name, None)
                command = dict(action='restrict', request_id=uid(), device_id=device, pairing_epoch=epoch,
                               grant_id=grant, policy_version=version)
                _save(db, grant, member, device, epoch, 'pending', version, data)
            elif action == 'revoke':
                stage_revoke(db, grant, now)
                audit(db, 'daily.revoke.pending', now, personal=True, member=member)
                return 202 if state != 'revoked' else 200, dict(grant_id=grant, status='revoking' if state != 'revoked' else 'revoked')
            else:
                raise AdminError(404)
            return _queue(db, member, grant, command, action, now)

    def cycle(self):
        w = self.warehouse
        with self.lock:
            try:
                with w.read_snapshot() as db:
                    row = db.execute('SELECT request_id,grant_id,command,failures FROM mac_daily_ops '
                                     'WHERE next_attempt<=? ORDER BY rowid LIMIT 1', (int(w.clock()),)).fetchone()
                if row is None:
                    return 30
                request, grant, raw, failures = row
                command = json.loads(raw)
                reply = self.client.request(command)
                # Superseded commands are never allowed to reactivate local publication.
                with w.transaction() as db:
                    if not db.execute('SELECT 1 FROM mac_daily_ops WHERE request_id=?', (request,)).fetchone():
                        return 0
                    member, device, epoch, state, version, data = _load(db, grant)
                    expected = {k: command[k] for k in ('request_id', 'device_id', 'pairing_epoch', 'grant_id', 'policy_version')}
                    expected['warehouse_id'] = w.config.warehouse_id
                    if (set(reply) != set(expected) | {'status'} or any(type(reply[k]) is not type(v) or reply[k] != v for k, v in expected.items())
                            or reply['status'] != ('revoked' if command['action'] == 'revoke' else 'active')
                            or version != command['policy_version']):
                        raise RelayUnavailable()
                    state = 'revoked' if command['action'] == 'revoke' else 'active'
                    _save(db, grant, member, device, epoch, state, version, data)
                    db.execute('DELETE FROM mac_daily_ops WHERE request_id=?', (request,))
                    audit(db, 'daily.' + state, int(w.clock()), personal=True, member=member)
                return 0
            except (KeyUnavailable, MacConflict, RelayUnavailable, ProtocolError, OSError, driver().Error,
                    ValueError, TypeError, KeyError):
                if 'row' in locals() and row is not None:
                    try:
                        with w.transaction() as db:
                            delay = min(300, 2 ** min(failures + 1, 8))
                            db.execute('UPDATE mac_daily_ops SET failures=failures+1,next_attempt=? WHERE request_id=?',
                                       (int(w.clock()) + delay, request))
                    except (KeyUnavailable, OSError, driver().Error, MacConflict, ProtocolError):
                        # Protected-data loss also prevents recording retry metadata.
                        # Keep the already-durable command for the next unlocked cycle.
                        return 30
                return 30


class MacDailyPublisher:
    def __init__(self, warehouse, client=None, builder=None, *, receipt_in_flight=lambda: False):
        self.receipt_in_flight = receipt_in_flight
        self.warehouse = warehouse
        cfg = warehouse.config
        self.client = client or RelayClient(cfg.relay_origin, cfg.consumer_principal_id, cfg.key_ids['consumer'],
            lambda: warehouse.credential('consumer'), clock=warehouse.clock)
        self.builder = builder
        self.lock = threading.Lock()
        self.failures = 0
        self.preparing = None
        self.idle_delay = 30
        self.sleep_checked = False

    def _refresh_sleep_history(self):
        """Repair old projections once, outside app startup and the receipt path."""
        from .summary import SummaryRepository, attributed_sleep_rows

        w = self.warehouse
        with w.transaction() as db:
            now = utc_now_iso()
            inserted = db.execute("INSERT OR IGNORE INTO schema_version(version, applied_at) "
                                  "VALUES ('sleep_wake_day_v1', ?)", (now,))
            if not inserted.rowcount:
                return
            # This marker, all dependent summaries and the publication input
            # revision commit together. A rollback leaves the upgrade retryable.
            for member, in db.execute("SELECT DISTINCT member_id FROM health_sleep_segments WHERE is_deleted=0"):
                dates = set()
                for day, row in attributed_sleep_rows(db, member):
                    if day != row["original_date"]:
                        dates.update((day, row["original_date"]))
                if dates:
                    repo = SummaryRepository(w.db_path, w.config.root, member_id=member, connection=db)
                    repo.refresh_ingest_windows(sorted(dates), now)
                    mark_dirty(db, member, w.clock())

    def _active(self, db, grant):
        member, device, epoch, state, version, data = _load(db, grant)
        if state != 'active':
            return None
        self.warehouse.pairing(db, device, epoch)
        if self.warehouse.pairing_member(db, device, epoch) != member:
            raise MacConflict()
        return member, device, epoch, version, data

    def _prepare(self):
        from .relay_daily_crypto import DailySizeError, history_reference, seal_daily
        if self.builder is None:
            from .daily_projection import build_projections
        else:
            build_projections = self.builder
        w = self.warehouse
        now = int(w.clock())
        today = datetime.fromtimestamp(now, ZoneInfo(w.config.timezone)).date().isoformat()
        with w.read_snapshot() as db:
            rows = db.execute("SELECT grant_id FROM mac_daily_grants WHERE state='active' ORDER BY rowid").fetchall()
            self.idle_delay = 5 if rows else 30
            for (grant,) in rows:
                active = self._active(db, grant)
                if active is None:
                    continue
                member, device, epoch, version, data = active
                source = _version(db, member)
                if (data.get('next_attempt', 0) > now
                        or data.get('blocked_input') == [source, today]):
                    continue
                pending = data.get('pending')
                if pending and (pending['input'] != source or pending['date'] != today
                                or pending['expires_at'] <= now):
                    pending = None
                if pending:
                    return grant, version, source, pending
                if (data.get('published_input') == source and data.get('published_date') == today
                        and data.get('expires_at', 0) > now + 3600):
                    continue
                self.preparing = (grant, version, source)
                current, history = (self.builder or build_projections)(db, member, device, today,
                    w.config.timezone, data['scope'], now)
                chosen = grant, member, device, epoch, version, source, data, current, history
                break
            else:
                return None
        grant, member, device, epoch, version, source, data, current, history = chosen
        binding = dict(warehouse_id=w.config.warehouse_id, device_id=device, pairing_epoch=epoch,
                       grant_id=grant, daily_signing_key_id=data['offer']['daily_signing_key_id'],
                       daily_recipient_key_id=data['recipient_key_id'], policy_version=version)
        sign = lambda payload: w.keys.sign_daily(binding['daily_signing_key_id'], payload)
        recipient = unb64(data['recipient_public'], 32)
        history_raw = None
        def semantic(value):
            if isinstance(value, dict):
                return {k: semantic(v) for k, v in value.items() if k != 'generated_at'}
            if isinstance(value, list):
                return [semantic(v) for v in value]
            return value
        history_digest = hashlib.sha256(canonical(semantic(history))).hexdigest() if history is not None else None
        existing = data.get('history')
        if (history is not None and existing and data.get('history_digest') == history_digest
                and data.get('published_date') == today and data.get('history_expires_at', 0) > now + 3600):
            reference = history_reference(unb64(existing))
        elif history is not None:
            try:
                history_raw = seal_daily(history, binding, recipient, sign, slot='history',
                    revision=data.get('history_revision', 0) + 1, issued_at=now)
                reference = history_reference(history_raw)
            except DailySizeError:
                # Replacing input may include deletions or narrowing. Never retain an older history here.
                current['history_status'] = 'failed'
                history_digest = None
                reference = None
        else:
            reference = None
        current_raw = seal_daily(current, binding, recipient, sign, slot='current',
            revision=data.get('current_revision', 0) + 1, issued_at=now, history_ref=reference)
        body = canonical(dict(current=json.loads(current_raw), history=json.loads(history_raw) if history_raw else None))
        if len(body) > 768 * 1024:
            raise ProtocolError('daily publish too large')
        pending = dict(body=b64(body), current=b64(current_raw), history=b64(history_raw) if history_raw else None,
            history_digest=history_digest, input=source, date=today, expires_at=now + 172800)
        with w.transaction() as db:
            active = self._active(db, grant)
            if active is None or active[3] != version or _version(db, member) != source:
                return None
            data = active[4]
            data['current_revision'] = json.loads(current_raw)['header']['revision']
            if history_raw:
                data['history_revision'] = json.loads(history_raw)['header']['revision']
            data['pending'] = pending
            _save(db, grant, member, device, epoch, 'active', version, data)
        return grant, version, source, pending

    def cycle(self):
        w = self.warehouse
        with self.lock:
            delivery = None
            self.preparing = None
            try:
                # Only yield to live intake. A crashed / replaced delivery can leave
                # an unposted receipt behind indefinitely, even after a newer A2.
                if self.receipt_in_flight():
                    return 1
                if not self.sleep_checked:
                    self._refresh_sleep_history()
                    self.sleep_checked = True
                delivery = self._prepare()
                if delivery is None:
                    self.failures = 0
                    return self.idle_delay
                grant, version, source, pending = delivery
                # Check again after encryption. HTTP sends only durable original bytes.
                with w.read_snapshot() as db:
                    active = self._active(db, grant)
                    if active is None or active[3] != version or _version(db, active[0]) != source:
                        return 0
                if self.receipt_in_flight():
                    return 1
                body = unb64(pending['body'])
                reply = self.client.request('POST', '/relay/v1/daily/publish', body)
                header = json.loads(unb64(pending['current']))['header']
                expected = dict(grant_id=grant, policy_version=version, revision=header['revision'],
                                current_sha256=hashlib.sha256(unb64(pending['current'])).hexdigest())
                if (not isinstance(reply, dict) or set(reply) != set(expected)
                        or any(type(reply[k]) is not type(v) or reply[k] != v for k, v in expected.items())):
                    raise RelayUnavailable()
                with w.transaction() as db:
                    active = self._active(db, grant)
                    if active is None or active[3] != version or active[4].get('pending') != pending:
                        return 0
                    member, device, epoch, _, data = active
                    data.update(published_input=source, published_date=pending['date'],
                                expires_at=pending['expires_at'], current=pending['current'], next_attempt=0,
                                published_at=int(w.clock()))
                    data.pop('publish_error', None)
                    data.pop('blocked_input', None)
                    if pending['history'] is not None:
                        data.update(history=pending['history'], history_digest=pending['history_digest'],
                            history_expires_at=json.loads(unb64(pending['history']))['header']['expires_at'])
                    elif header['history_ref'] is None:
                        for key in ('history', 'history_digest', 'history_expires_at'):
                            data.pop(key, None)
                    data.pop('pending', None)
                    _save(db, grant, member, device, epoch, 'active', version, data)
                    audit(db, 'daily.publish', int(w.clock()), personal=True, member=member)
                self.failures = 0
                return 0
            except (KeyUnavailable, MacConflict, RelayUnavailable, ProtocolError, OSError, driver().Error,
                    ValueError, TypeError, KeyError) as error:
                self.failures = min(self.failures + 1, 8)
                target = delivery or self.preparing
                if target:
                    try:
                        with w.transaction() as db:
                            active = self._active(db, target[0])
                            if active and active[3] == target[1]:
                                member, device, epoch, version, data = active
                                delay = min(300, 2 ** self.failures)
                                data['next_attempt'] = int(w.clock()) + delay
                                code = getattr(error, 'status', None)
                                state = 'active'
                                if isinstance(error, KeyUnavailable):
                                    category = 'protected_key'
                                elif isinstance(error, RelayUnavailable):
                                    category = 'version_conflict' if code == 409 else 'transport'
                                    if code == 409:
                                        state = 'conflict'
                                    elif code in (400, 401, 403, 404, 405, 413, 415):
                                        category = 'rejected'
                                        data['blocked_input'] = [target[2], datetime.fromtimestamp(
                                            w.clock(), ZoneInfo(w.config.timezone)).date().isoformat()]
                                else:
                                    category = 'projection_or_capacity'
                                    data['blocked_input'] = [target[2], datetime.fromtimestamp(
                                        w.clock(), ZoneInfo(w.config.timezone)).date().isoformat()]
                                data['publish_error'] = category
                                _save(db, target[0], member, device, epoch, state, version, data)
                    except (KeyUnavailable, OSError, driver().Error, MacConflict, ProtocolError):
                        return 30
                return min(300, 2 ** self.failures)
