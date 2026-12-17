"""Synthetic owner-side daily authorization, restart and publication isolation."""
import hashlib
import json
import os
import uuid

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from health_server.mac_config import FAMILY_PERSONAL_PROFILE, MacConfig
from health_server.mac_daily import DEVICE_DOMAIN, MacDailyAdmin, MacDailyPublisher, mark_dirty
from health_server.mac_family_admin import AdminError
from health_server.mac_keys import FileKeys, KeyUnavailable
from health_server.mac_relay import RelayUnavailable
from health_server.mac_store import MacWarehouse
from health_server.relay_config import pairing_mapping, parse_pairing
from health_server.relay_crypto import b64, canonical, unb64


def uid():
    return str(uuid.uuid4())


@pytest.fixture
def daily(tmp_path):
    folder = tmp_path / 'keys'
    folder.mkdir(mode=0o700)
    keys = FileKeys(folder)
    ids = {purpose: uid() for purpose in ('warehouse', 'recipient', 'receipt', 'consumer', 'admin')}
    for purpose, key in ids.items():
        keys.create(purpose, key)
    cfg = MacConfig.from_mapping(dict(profile=FAMILY_PERSONAL_PROFILE, synthetic_only=False,
        root=str(tmp_path / 'warehouse'), warehouse_id=uid(), key_ids=ids, consumer_principal_id=uid(),
        relay_origin='https://relay.example.test', key_provider='file', key_directory=str(folder),
        port=18887, pairings=[]))
    MacWarehouse.initialize(cfg, keys)
    clock = [1800000000]
    w = MacWarehouse(cfg, keys, clock=lambda: clock[0])
    path = tmp_path / 'admin.json'
    w.issue_desktop_token(path, purpose='desktop_admin')
    token = unb64(json.loads(path.read_text())['token'])
    signature = ed25519.Ed25519PrivateKey.generate()
    p = parse_pairing(dict(warehouse_id=cfg.warehouse_id, device_id=uid(), pairing_epoch=uid(),
        device_signing_key_id=uid(), device_public=b64(signature.public_key().public_bytes_raw()),
        **{key: value for kind in ('recipient', 'receipt') for key, value in
           [(kind + '_key_id', cfg.key_ids[kind]), (kind + '_public', b64(keys.public(kind, cfg.key_ids[kind])))]}))
    with w.transaction() as db:
        member = db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
        db.execute('INSERT INTO rm3_pairings(member_id,device_id,epoch,body) VALUES (?,?,?,?)',
                   (member, p.device_id, p.pairing_epoch, canonical(pairing_mapping(p))))
        db.execute("INSERT INTO member_devices VALUES (?,?,?,?,'active','now',NULL)",
                   (p.device_id, member, 'Synthetic phone', p.pairing_epoch))
    scope = dict(groups=['activity', 'body', 'heart', 'sleep'], days=60, briefs=False, hide_scores=False)
    return w, clock, token, p, signature, member, scope


class GrantClient:
    def __init__(self, w):
        self.w = w
        self.commands = []
        self.fail = False
        self.wrong = False

    def request(self, command):
        self.commands.append(command)
        if self.fail:
            raise RelayUnavailable(503)
        result = {k: command[k] for k in ('request_id', 'device_id', 'pairing_epoch', 'grant_id', 'policy_version')}
        return result | dict(warehouse_id=self.w.config.warehouse_id,
                             status='revoked' if command['action'] == 'revoke' else 'active',
                             **({'request_id': uid()} if self.wrong else {}))


def offer_response(daily):
    w, _, token, p, signature, _, scope = daily
    client = GrantClient(w)
    admin = MacDailyAdmin(w, client)
    _, value = admin.dispatch(token, 'offers', dict(device_id=p.device_id, pairing_epoch=p.pairing_epoch, scope=scope))
    offer = value['offer']
    recipient = x25519.X25519PrivateKey.generate()
    response = dict(protocol='oha-daily-response-v1', grant_id=offer['grant_id'],
        offer_sha256=hashlib.sha256(canonical(offer)).hexdigest(), device_id=p.device_id,
        pairing_epoch=p.pairing_epoch, device_signing_key_id=p.device_signing_key_id,
        daily_recipient_key_id=uid(), daily_recipient_public=b64(recipient.public_key().public_bytes_raw()), scope=scope)
    response['proof'] = b64(signature.sign(DEVICE_DOMAIN + canonical(response)))
    code = f"{int.from_bytes(hashlib.sha256(canonical(response)).digest()[:8], 'big') % 1000000:06d}"
    return admin, client, offer, response, code, recipient


def activate(daily):
    admin, client, offer, response, code, recipient = offer_response(daily)
    w, _, token, *_ = daily
    assert admin.dispatch(token, 'confirm', dict(grant_id=offer['grant_id'], response=response,
                                                confirmation_code=code))[0] == 202
    assert admin.cycle() == 0
    return admin, client, offer, recipient


def test_offer_confirm_retry_restart_and_revoke_preserve_upload(daily):
    w, clock, token, p, _, _, _ = daily
    admin, client, offer, response, code, _ = offer_response(daily)
    body = dict(grant_id=offer['grant_id'], response=response, confirmation_code=code)
    assert admin.dispatch(token, 'confirm', body)[0] == 202
    assert admin.dispatch(token, 'confirm', body)[0] == 202
    client.fail = True
    assert admin.cycle() == 30
    first = client.commands[0]
    clock[0] += 3
    client.fail = False
    admin = MacDailyAdmin(MacWarehouse(w.config, w.keys, clock=w.clock), client)
    assert admin.cycle() == 0
    assert client.commands[1] == first
    assert admin.dispatch(token, 'confirm', body)[1]['status'] == 'active'
    assert admin.dispatch(token, 'revoke', dict(grant_id=offer['grant_id']))[0] == 202
    assert admin.cycle() == 0
    with w.read_snapshot() as db:
        assert w.pairing(db, p.device_id, p.pairing_epoch) == p
        assert db.execute('SELECT state FROM mac_daily_grants').fetchone()[0] == 'revoked'
    with pytest.raises(AdminError):
        admin.dispatch(token, 'confirm', body)


@pytest.mark.parametrize('mutation', ['signature', 'scope', 'expired', 'member', 'code'])
def test_confirmation_rejects_wrong_binding_and_scope(daily, mutation):
    admin, _, offer, response, code, _ = offer_response(daily)
    w, clock, token, _, _, _, _ = daily
    if mutation == 'expired':
        clock[0] += 600
    elif mutation == 'signature':
        response['proof'] = b64(os.urandom(64))
        code = f"{int.from_bytes(hashlib.sha256(canonical(response)).digest()[:8], 'big') % 1000000:06d}"
    elif mutation == 'scope':
        response['scope'] = response['scope'] | dict(briefs=True)
    elif mutation == 'member':
        response['device_id'] = uid()
    else:
        code = 'wrong'
    if mutation in ('member', 'scope'):
        code = f"{int.from_bytes(hashlib.sha256(canonical(response)).digest()[:8], 'big') % 1000000:06d}"
    with pytest.raises((AdminError, ValueError)):
        admin.dispatch(token, 'confirm', dict(grant_id=offer['grant_id'], response=response, confirmation_code=code))
    with w.read_snapshot() as db:
        assert db.execute('SELECT count(*) FROM mac_daily_ops').fetchone()[0] == 0


def test_restrict_waits_for_bound_remote_confirmation(daily):
    admin, client, offer, _ = activate(daily)
    w, clock, token, _, _, _, scope = daily
    narrowed = scope | dict(days=1, hide_scores=True)
    assert admin.dispatch(token, 'restrict', dict(grant_id=offer['grant_id'], scope=narrowed))[0] == 202
    client.wrong = True
    assert admin.cycle() == 30
    with w.read_snapshot() as db:
        assert db.execute('SELECT state,version FROM mac_daily_grants').fetchone() == ('pending', 2)
    clock[0] += 3
    client.wrong = False
    assert admin.cycle() == 0
    with pytest.raises(AdminError):
        admin.dispatch(token, 'restrict', dict(grant_id=offer['grant_id'], scope=scope))


class PublishClient:
    def __init__(self):
        self.bodies = []
        self.fail = True

    def request(self, method, path, raw):
        assert (method, path) == ('POST', '/relay/v1/daily/publish')
        self.bodies.append(raw)
        if self.fail:
            raise RelayUnavailable(503)
        current = json.loads(raw)['current']
        h = current['header']
        return dict(grant_id=h['grant_id'], policy_version=h['policy_version'], revision=h['revision'],
                    current_sha256=hashlib.sha256(canonical(current)).hexdigest())


def test_publisher_reuses_durable_ciphertext_and_preserves_versions(daily, monkeypatch):
    # The projection builder is tested independently. This fixture isolates transport state.
    from health_server import relay_daily_crypto
    w, clock, token, p, _, member, _ = daily
    admin, _, offer, _ = activate(daily)
    client = PublishClient()
    def builder(db, member, device, day, timezone, scope, now):
        return ({'marker': 'current'}, {'marker': 'history'})
    def seal(projection, binding, recipient, sign, *, slot, revision, issued_at, history_ref=None):
        raw = canonical(dict(header=dict(binding, slot=slot, revision=revision, issued_at=issued_at,
                         expires_at=issued_at + (172800 if slot == 'current' else 259200), history_ref=history_ref),
                         enc='synthetic', ciphertext=projection))
        signature = sign(b'OHA-DAILY-ENVELOPE-v1\n' + raw)
        return canonical(json.loads(raw) | dict(signature=b64(signature)))
    monkeypatch.setattr(relay_daily_crypto, 'seal_daily', seal)
    monkeypatch.setattr(relay_daily_crypto, 'history_reference', lambda raw: dict(
        revision=json.loads(raw)['header']['revision'], sha256=hashlib.sha256(raw).hexdigest()))
    publisher = MacDailyPublisher(w, client, builder)
    assert publisher.cycle() == 2
    clock[0] += 3
    client.fail = False
    assert MacDailyPublisher(w, client, builder).cycle() == 0
    assert client.bodies[0] == client.bodies[1]
    assert publisher.cycle() == 5
    clock[0] += 10
    with w.transaction() as db:
        mark_dirty(db, member, clock[0])
    assert publisher.cycle() == 0
    assert json.loads(client.bodies[-1])['history'] is None
    current = json.loads(client.bodies[-1])['current']
    assert current['header']['revision'] == 2
    assert current['header']['history_ref']['revision'] == 1
    # A revoke immediately stops local publication before Relay has acknowledged it.
    admin.dispatch(token, 'revoke', dict(grant_id=offer['grant_id']))
    assert publisher.cycle() == 30


def test_key_loss_during_retry_metadata_preserves_pending_command(daily, monkeypatch):
    admin, client, offer, response, code, _ = offer_response(daily)
    w, _, token, *_ = daily
    admin.dispatch(token, 'confirm', dict(grant_id=offer['grant_id'], response=response, confirmation_code=code))
    original = w.keys.load
    def fail_after_read(command):
        def missing(*args, **kwargs):
            raise KeyUnavailable()
        monkeypatch.setattr(w.keys, 'load', missing)
        raise RelayUnavailable(503)
    client.request = fail_after_read
    assert admin.cycle() == 30
    monkeypatch.setattr(w.keys, 'load', original)
    with w.read_snapshot() as db:
        assert db.execute('SELECT count(*) FROM mac_daily_ops').fetchone()[0] == 1
        assert db.execute('SELECT state FROM mac_daily_grants').fetchone()[0] == 'pending'


def test_relay_version_conflict_stops_same_ciphertext_retry(daily):
    w, _, token, *_ = daily
    admin, _, offer, _ = activate(daily)
    class ConflictClient:
        calls = 0
        def request(self, *args):
            self.calls += 1
            raise RelayUnavailable(409)
    client = ConflictClient()
    publisher = MacDailyPublisher(w, client)
    assert publisher.cycle() == 2
    assert client.calls == 1
    assert publisher.cycle() == 30
    assert client.calls == 1
    with w.read_snapshot() as db:
        state, raw = db.execute('SELECT state,body FROM mac_daily_grants').fetchone()
        assert state == 'conflict'
        assert json.loads(raw)['publish_error'] == 'version_conflict'
    assert admin.dispatch(token, 'revoke', dict(grant_id=offer['grant_id']))[0] == 202


def test_upgrade_repairs_published_history_without_new_samples(daily, monkeypatch):
    from datetime import datetime, timedelta
    from zoneinfo import ZoneInfo
    from health_server import summary
    from health_server.relay_daily_crypto import open_daily

    w, clock, _, device, _, member, _ = daily
    _, _, offer, recipient = activate(daily)
    client = PublishClient()
    client.fail = False
    today = datetime.fromtimestamp(clock[0], ZoneInfo(w.config.timezone)).date()
    first, second = [str(today - timedelta(days=n)) for n in (2, 1)]
    with w.transaction() as db:
        for stage, begin, finish in [('core', first+'T23:00:00Z', first+'T23:30:00Z'),
                                     ('deep', first+'T23:30:00Z', second+'T07:00:00Z')]:
            raw = json.dumps({'_mvp_affected_dates': [begin[:10], finish[:10]], '_mvp_timezone': 'Z'})
            db.execute('INSERT INTO health_sleep_segments '
                       '(member_id,id,external_uuid,stage,start_time_utc,end_time_utc,local_date,'
                       'device_id,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                       (member, uid(), uid(), stage, begin, finish, begin[:10], device.device_id, raw, finish, finish))
        original = db.execute('SELECT * FROM health_sleep_segments ORDER BY id').fetchall()

    def published_hours():
        delivery = json.loads(client.bodies[-1])
        current, history = delivery['current'], delivery['history']
        assert current['header']['history_ref']['sha256'] == hashlib.sha256(canonical(history)).hexdigest()
        fields = ('warehouse_id', 'device_id', 'pairing_epoch', 'grant_id', 'daily_signing_key_id',
                  'daily_recipient_key_id', 'policy_version')
        binding = {key: current['header'][key] for key in fields}
        payload = open_daily(canonical(history), binding, unb64(offer['daily_signing_public']), recipient, 'history', clock[0])
        return [next(x['value'] for x in row['readiness']['factors'] if x['key'] == 'sleep')
                for row in payload['days'][-2:]]

    # Write a real, still-valid encrypted history using the old segment-by-segment attribution.
    with monkeypatch.context() as old:
        attributed = summary.attributed_sleep_rows

        def legacy(*args):
            for _, row in attributed(*args):
                yield row['original_date'], row

        old.setattr(summary, 'attributed_sleep_rows', legacy)
        with w.transaction() as db:
            summary.SummaryRepository(w.db_path, w.config.root, member_id=member, connection=db).refresh_ingest_windows(
                [first, second], 'then')
        assert MacDailyPublisher(w, client).cycle() == 0
        assert published_hours() == [.5, 7.5]
    clock[0] += 10
    with w.transaction() as db:
        db.execute("DELETE FROM schema_version WHERE version='sleep_wake_day_v1'")
    upgraded = MacWarehouse(w.config, w.keys, clock=w.clock)
    publisher = MacDailyPublisher(upgraded, client)
    with monkeypatch.context() as failed:
        def key_lost(*args):
            raise KeyUnavailable()
        failed.setattr('health_server.mac_daily.mark_dirty', key_lost)
        assert publisher.cycle() > 0
    with upgraded.read_snapshot() as db:
        assert db.execute("SELECT 1 FROM schema_version WHERE version='sleep_wake_day_v1'").fetchone() is None
        assert db.execute("SELECT DISTINCT generated_at FROM health_daily_summary").fetchall() == [('then',)]
    assert len(client.bodies) == 1
    assert publisher.cycle() == 0
    assert published_hours() == [None, 8]
    with upgraded.read_snapshot() as db:
        assert db.execute('SELECT * FROM health_sleep_segments ORDER BY id').fetchall() == original
        assert not db.execute('SELECT * FROM rm3_batches').fetchall()
        values = db.execute('SELECT summary_json FROM health_daily_summary WHERE member_id=? '
                            'AND local_date IN (?,?) ORDER BY local_date', (member, first, second)).fetchall()
        assert [json.loads(v)['metrics'].get('sleep_duration_h') for v, in values] == [None, 8]
    assert MacDailyPublisher(upgraded, client).cycle() == 5
    assert len(client.bodies) == 2
