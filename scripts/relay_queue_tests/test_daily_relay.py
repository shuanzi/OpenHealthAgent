import hashlib
import json

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from health_server.relay_api import RelayApp
from health_server.relay_config import FAMILY_RELAY_PROFILE, RelayConfig, pairing_mapping
from health_server.relay_crypto import b64, canonical
from health_server.relay_daily_crypto import seal_daily, history_reference
from health_server.relay_queue import RelayQueue
from test_api import call
from test_queue import keys, setup, uid


@pytest.fixture
def family_daily(setup, tmp_path):
    _, _, clock, upload, consumer, raw, pairing, _ = setup
    admin = ed25519.Ed25519PrivateKey.generate()
    config = RelayConfig.from_mapping(dict(profile=FAMILY_RELAY_PROFILE, synthetic_only=False,
        warehouse_id=pairing.warehouse_id, volume_id=uid(), pairings=[pairing_mapping(pairing)],
        admin_key_id=uid(), admin_public_key=b64(admin.public_key().public_bytes_raw()),
        credentials=[{k:v for k,v in vars(c).items() if v is not None} | {'secret': b64(c.secret)}
                     for c in (upload,consumer)]), tmp_path/'daily')
    RelayQueue.initialize(config)
    queue = RelayQueue(config, clock=lambda:clock[0])
    app = RelayApp(queue)
    signer = ed25519.Ed25519PrivateKey.generate()
    recipient = x25519.X25519PrivateKey.generate().public_key().public_bytes_raw()
    binding = dict(warehouse_id=pairing.warehouse_id, device_id=pairing.device_id,
                   pairing_epoch=pairing.pairing_epoch, grant_id=uid(), daily_signing_key_id=uid(),
                   daily_recipient_key_id=uid(), policy_version=1)

    def manage(action='enable', version=1, **override):
        obj = dict(binding, protocol='oha-daily-admin-v1', action=action, policy_version=version,
                   request_id=uid(), nonce=uid(), issued_at=clock[0])
        if action=='enable':
            obj['daily_signing_public'] = b64(signer.public_key().public_bytes_raw())
        else:
            del obj['daily_signing_key_id'], obj['daily_recipient_key_id']
        obj.update(override)
        body = canonical(obj)
        return call(app,'POST','/relay/v1/admin/daily',body=body,
                    extra={'Content-Type':'application/json','X-OHA-Admin-Key-Id':config.admin_key_id,
                           'X-OHA-Admin-Signature':b64(admin.sign(b'OHA-DAILY-ADMIN-v1\n'+body))})

    def seal(slot='current', revision=1, history=None, version=1, **override):
        return seal_daily({'sentinel':'personal data'}, dict(binding,policy_version=version)|override,
            recipient,signer.sign,slot=slot,revision=revision,issued_at=clock[0],
            history_ref=history_reference(history) if history else None)

    def publish(current,history=None):
        return call(app,'POST','/relay/v1/daily/publish',credential=consumer,now=clock[0],
            extra={'Content-Type':'application/json'},
            body=canonical(dict(current=json.loads(current),history=json.loads(history) if history else None)))

    def read(slot='current'):
        return call(app,'GET','/relay/v1/daily/'+slot,credential=upload,now=clock[0])
    return queue,clock,manage,seal,publish,read,upload,raw


def test_daily_atomic_publish_restart_restrict_revoke(family_daily):
    q,clock,manage,seal,publish,read,u,raw=family_daily
    assert read().status_code == 403
    rid=uid()
    assert manage(request_id=rid).json()['status']=='active'
    assert manage(request_id=rid).status_code==200
    assert read().status_code==204
    h=seal('history')
    c=seal(history=h)
    assert publish(c).status_code==409
    assert publish(c,h).json()['current_sha256']==hashlib.sha256(c).hexdigest()
    assert publish(c,h).status_code==200
    assert read('history').content==h and read().content==c
    assert b'personal data' not in c+h and read().headers['cache-control']=='no-store'
    assert publish(seal(history=h)).status_code==409
    c2=seal(revision=2,history=h)
    assert publish(c2,seal('history',2)).status_code==409
    assert read().content==c
    assert publish(c2).status_code==200
    assert publish(c,h).status_code==409
    assert publish(seal(revision=3,device_id=uid())).status_code>=400
    assert read().content==c2
    assert call(RelayApp(RelayQueue(q.config,clock=lambda:clock[0])),'GET','/relay/v1/daily/current',
                credential=u,now=clock[0]).content==c2
    assert manage('restrict',2).status_code==200
    assert read().status_code==204 and read('history').status_code==204
    assert publish(c2).status_code==409
    assert publish(seal(version=2,revision=3)).status_code==200
    assert manage('revoke',3).json()['status']=='revoked'
    assert manage(request_id=rid).json()['status']=='revoked'
    assert read().status_code==403
    assert q.enqueue(u,raw)[0]==202


def test_daily_limits_expiry_and_device_revocation(family_daily):
    q,clock,manage,seal,publish,read,u,_=family_daily
    assert manage().status_code==200
    h=seal('history')
    current=seal(history=h)
    q.free_bytes=lambda:0
    assert publish(current,h).status_code==507
    q.free_bytes=lambda:2**30
    assert publish(current,h).status_code==200
    clock[0]+=172799
    assert read().content==current
    clock[0]+=1
    assert read().status_code==read('history').status_code==204
    q.sweep()
    assert publish(seal(revision=2,history=h)).status_code==200
    clock[0]+=86400
    assert read('history').status_code==204 and read().status_code==200
    q.revoke_device(u.device_id,u.pairing_epoch)
    assert read().status_code==401
    with q.transaction(write=False) as db:
        assert db.execute('SELECT count(*) FROM daily_grants WHERE revoked=0 OR current_body IS NOT NULL OR history_body IS NOT NULL').fetchone()[0]==0


def test_daily_revoke_before_enable_and_legacy_route(family_daily,setup):
    _,_,manage,_,_,read,*_=family_daily
    assert manage('revoke',2).status_code==200
    assert manage().json()['status']=='revoked'
    assert read().status_code==403
    assert call(RelayApp(setup[1]),'GET','/relay/v1/daily/current').status_code==404


def test_legacy_family_schema_after_rollback_and_reupgrade(family_daily):
    from health_server.relay_queue import BASE_TABLES, ADMIN_TABLES, MAILBOX_TABLE
    from health_server.relay_config import RelayConfigError
    from health_server.relay_daily import rollback
    q,clock,manage,seal,publish,read,u,raw=family_daily
    def assert_legacy():
        with q.transaction(write=False) as db:
            tables={row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            assert tables==BASE_TABLES | ADMIN_TABLES | {MAILBOX_TABLE}
    assert_legacy()
    assert manage().status_code==200
    assert publish(seal()).status_code==200
    with pytest.raises(RelayConfigError):
        rollback(q)
    assert read().status_code==200
    _,a1=q.enqueue(u,raw)
    assert manage('revoke',3).status_code==200
    rollback(q)
    assert_legacy()
    assert q.status(u,a1['envelope_id'])['status']=='queued'
    # An old process can continue using its unchanged upload tables.
    reopened=RelayQueue(q.config,clock=lambda:clock[0])
    assert reopened.status(u,a1['envelope_id'])['status']=='queued'
    assert_legacy()
    assert read().status_code==403
    # A fresh command with the old grant ID still fails closed after re-upgrade.
    assert manage().json()['status']=='revoked'
    assert read().status_code==403
