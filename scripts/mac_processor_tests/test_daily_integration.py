"""Synthetic family account. Only the HTTPS socket is replaced by an in-process ASGI transport."""
import hashlib
import json
from datetime import datetime, timedelta
from email.utils import formatdate
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519
from starlette.testclient import TestClient

from health_server.mac_agent_api import MacAgentAPI
from health_server.mac_api import MacAPI
from health_server.mac_daily import MacDailyPublisher
from health_server.mac_relay import MacPuller, RelayClient
from health_server.relay_api import RelayApp
from health_server.relay_config import FAMILY_RELAY_PROFILE, RelayConfig, pairing_mapping, parse_pairing
from health_server.relay_crypto import ProtocolError, b64, canonical, seal_batch, unb64, verify_receipt
from health_server.relay_daily_crypto import open_daily
from health_server.relay_queue import RelayQueue
from test_daily import PublishClient, activate, daily, offer_response, uid


def test_daily_ingest_receipt_publish_read_restrict_and_revoke(daily, tmp_path, monkeypatch):
    w, clock, token, p, device, member, scope = daily
    cfg = w.config
    upload = dict(principal_id=uid(), key_id=uid(), role='upload', warehouse_id=cfg.warehouse_id,
                  device_id=p.device_id, pairing_epoch=p.pairing_epoch, secret=b64(bytes(range(32))))
    consumer = dict(principal_id=cfg.consumer_principal_id, key_id=cfg.key_ids['consumer'], role='consumer',
                    warehouse_id=cfg.warehouse_id, secret=b64(w.credential('consumer')))
    admin_id = cfg.key_ids['admin']
    config = RelayConfig.from_mapping(dict(profile=FAMILY_RELAY_PROFILE, warehouse_id=cfg.warehouse_id,
        synthetic_only=False, admin_key_id=admin_id, admin_public_key=b64(w.keys.public('admin',admin_id)),
        volume_id=uid(),pairings=[pairing_mapping(p)],credentials=[upload,consumer]),tmp_path/'relay')
    RelayQueue.initialize(config)
    q = RelayQueue(config,clock=w.clock)
    remote = TestClient(RelayApp(q),base_url=cfg.relay_origin)
    def exchange(url,method,headers,body,**kwargs):
        assert url.startswith(cfg.relay_origin+'/')
        response = remote.request(method,urlsplit(url).path,headers=headers,content=body)
        return response.status_code,response.content,formatdate(clock[0],usegmt=True)
    monkeypatch.setattr('health_server.mac_relay.exchange',exchange)
    monkeypatch.setattr('health_server.mac_daily.exchange',exchange)
    phone = RelayClient(cfg.relay_origin,upload['principal_id'],upload['key_id'],
                        lambda:unb64(upload['secret']),clock=w.clock)
    puller = MacPuller(w)
    api = MacAPI(w,puller)
    admin = api.family_admin.daily
    desktop = TestClient(api,base_url='http://127.0.0.1:18887',client=('127.0.0.1',12345))
    def manage(action,body):
        return desktop.post('/local/v2/daily/'+action, json=body, headers={'Authorization':'Bearer '+b64(token)})
    selected = dict(device_id=p.device_id,pairing_epoch=p.pairing_epoch)
    assert desktop.post('/local/v2/daily/status',json=selected).status_code==401
    assert manage('status',selected).json()['status']=='disabled'
    scope = scope | dict(briefs=True, groups=sorted([*scope['groups'], 'optionalEnhanced']))
    _, _, offer, response, code, recipient = offer_response((*daily[:-1], scope))
    grant = offer['grant_id']
    assert manage('confirm',dict(grant_id=grant,response=response,confirmation_code=code)).status_code==202
    assert admin.cycle()==0
    today = datetime.fromtimestamp(clock[0],ZoneInfo(cfg.timezone)).date()
    with w.transaction() as db:
        db.execute("INSERT INTO registered_devices(member_id,device_id,secret_ref,status,created_at) "
                   "VALUES (?,?,'relay-public','active','now')", (member,p.device_id))
        db.execute('INSERT OR REPLACE INTO member_preferences(member_id,step_target,updated_at) VALUES (?,?,?)',
                   (member,8000,'2027-01-01T00:00:00Z'))
    dates = [str(today-timedelta(days=i)) for i in (1,0)]
    samples = [dict(external_uuid=uid(),metric_type='steps',original_type='steps',value=9000,operation='upsert',
                    unit='count',start_time=d+'T00:00:00Z',end_time=d+'T01:00:00Z') for d in dates]
    batch = dict(batch_id=uid(),device_id=p.device_id,source='healthkit',sent_at=dates[-1]+'T02:00:00Z',
                 samples=samples,sleep_segments=[],workouts=[])
    # A previous envelope was committed before a crash and will never be claimed again.
    # Its replacement must not leave the entire family waiting for an impossible A2.
    w.accept(seal_batch(batch,p,device))
    raw = seal_batch(batch,p,device)
    a1 = phone.request('POST','/relay/v1/envelopes',raw)
    assert a1['status']=='queued'
    assert puller.cycle()==0 and puller.state=='stored',puller.state
    path = '/relay/v1/envelopes/'+a1['envelope_id']
    a2 = phone.request('GET',path)
    assert a2['status']=='committed'
    verify_receipt(canonical(a2['receipt']),raw,p)
    with w.read_snapshot() as db:
        assert db.execute('SELECT count(*) FROM rm3_receipts WHERE posted=0').fetchone()[0]==1
    busy = [True]
    pub = MacDailyPublisher(w, receipt_in_flight=lambda:busy[0])
    assert pub.cycle()>0
    assert phone.request('GET','/relay/v1/daily/current') is None
    busy[0] = False
    assert pub.cycle()==0
    def read(slot, version):
        obj = phone.request('GET','/relay/v1/daily/'+slot)
        binding = {key:offer[key] for key in ('device_id','warehouse_id','pairing_epoch','grant_id','daily_signing_key_id')}
        binding.update(daily_recipient_key_id=response['daily_recipient_key_id'],policy_version=version)
        return obj,open_daily(canonical(obj),binding,unb64(offer['daily_signing_public']),recipient,slot,clock[0])
    current, day = read('current',1)
    history, previous = read('history',1)
    assert current['header']['history_ref']['sha256']==hashlib.sha256(canonical(history)).hexdigest()
    assert day['member_id']==previous['member_id']==member
    assert day['days'][0]['local_date']==dates[1] and previous['days'][-1]['local_date']==dates[0]
    assert day['days'][0]['week']['current']['step_days'] >= 1
    assert previous['days'][-1]['week']['current']['step_days'] >= 1
    assert len(previous['days'])==59
    assert day['days'][0]['briefs'] == []
    # A later archive alone must republish today without replacing the history ciphertext.
    clock[0] += 10
    with w.transaction() as db:
        status, _ = MacAgentAPI(w, puller).write_record(db, member, uid(), dict(
            record_type='daily_brief', local_date=dates[1], record_key='evening_review',
            title='合成晚报', summary_markdown='**合成记录**。', payload_json={'internal': 'NOT_FOR_PHONE'}))
        assert status == 201
    assert pub.cycle() == 0
    updated, evening = read('current', 1)
    assert updated['header']['revision'] > current['header']['revision']
    assert updated['header']['history_ref'] == current['header']['history_ref']
    assert read('history', 1)[0] == history
    assert evening['days'][0]['briefs'][0]['slot'] == 'evening_review'
    assert 'NOT_FOR_PHONE' not in json.dumps(evening)
    assert manage('restrict',dict(grant_id=grant,scope=scope|dict(days=1,hide_scores=True))).status_code==202
    assert admin.cycle()==0
    assert phone.request('GET','/relay/v1/daily/current') is None
    assert pub.cycle()==0
    limited = read('current', 2)[1]
    assert limited['hide_scores_mode'] is True
    assert limited['days'][0]['briefs'] == []
    assert phone.request('GET','/relay/v1/daily/history') is None
    assert manage('revoke',dict(grant_id=grant)).status_code==202
    assert admin.cycle()==0
    assert phone.request('GET',path)==a2
    assert q.status(config.credentials[0],a1['envelope_id'])['status']=='committed'


def test_two_members_three_phones_do_not_share_analysis_or_decryption_keys(daily):
    w, clock, token, pairing, _, member, scope = daily
    other = uid()
    phones = [daily]
    with w.transaction() as db:
        db.execute('INSERT INTO family_members VALUES (?,?,?,?,?,?,?)',
                   (other, 'other', 'Synthetic other', 'member', 0, '2026-01-01', '2026-01-01'))
        for owner in (member, other):
            key = ed25519.Ed25519PrivateKey.generate()
            raw = pairing_mapping(pairing) | dict(device_id=uid(), pairing_epoch=uid(),
                device_signing_key_id=uid(), device_public=b64(key.public_key().public_bytes_raw()))
            p = parse_pairing(raw)
            db.execute('INSERT INTO rm3_pairings(member_id,device_id,epoch,body) VALUES (?,?,?,?)',
                       (owner, p.device_id, p.pairing_epoch, canonical(raw)))
            db.execute("INSERT INTO member_devices VALUES (?,?,?,?,'active','now',NULL)",
                       (p.device_id, owner, 'Synthetic phone', p.pairing_epoch))
            phones.append((w, clock, token, p, key, owner, scope))
    grants = [activate(phone) for phone in phones]
    client = PublishClient()
    client.fail = False
    publisher = MacDailyPublisher(w, client)
    for _ in phones:
        assert publisher.cycle() == 0
    assert publisher.cycle() > 0
    messages = {item['header']['grant_id']: item for item in
                (json.loads(raw)['current'] for raw in client.bodies)}
    assert len(messages) == 3
    assert len({item['header']['daily_recipient_key_id'] for item in messages.values()}) == 3
    for index, (_, _, offer, recipient) in enumerate(grants):
        obj = messages[offer['grant_id']]
        binding = {k: offer[k] for k in ('device_id', 'warehouse_id', 'pairing_epoch', 'grant_id', 'daily_signing_key_id')}
        binding.update(daily_recipient_key_id=obj['header']['daily_recipient_key_id'], policy_version=1)
        signing = unb64(offer['daily_signing_public'])
        result = open_daily(canonical(obj), binding, signing, recipient, 'current', clock[0])
        assert result['member_id'] == phones[index][5]
        for other_index, (_, _, _, wrong_key) in enumerate(grants):
            if other_index != index:
                with pytest.raises(ProtocolError):
                    open_daily(canonical(obj), binding, signing, wrong_key, 'current', clock[0])
