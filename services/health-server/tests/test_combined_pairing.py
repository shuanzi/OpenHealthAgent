"""One phone scan and one human confirmation, with a real isolated Relay."""
import hashlib
import json
import os

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

from health_server.family_schema import primary_member
from health_server.mac_family_admin import MacFamilyAdmin, mailbox_aad, mailbox_keys
from health_server.relay_crypto import b64, canonical, unb64
from test_fm1_family_warehouse import family, uid
from test_fm2_relay_admin import RelayEnvironment, device_response
from test_ftue_mailbox_and_bootstrap import ENROLL, INVITE, MAC_BOX, RELAY_BOX

SCOPE = dict(groups=['activity', 'body', 'heart', 'optionalEnhanced', 'sleep'], days=60,
             hide_scores=False, briefs=False)
LIMITED = dict(groups=['sleep'], days=7, hide_scores=True, briefs=False)


def reply(invite, scope=SCOPE, *, other_signer=False, modify=None, key=None, recipient=None):
    key = key or Ed25519PrivateKey.generate()
    recipient = recipient or X25519PrivateKey.generate()
    signing_id = uid()
    offer = dict(protocol='oha-daily-offer-v1', **invite['daily_offer'],
                 **{k: invite[k] for k in ('warehouse_id', 'member_id', 'relay_origin', 'device_id',
                                           'pairing_epoch', 'expires_at')})
    binding = dict(device_id=invite['device_id'], pairing_epoch=invite['pairing_epoch'],
                   device_signing_key_id=signing_id)
    nested = ''
    if scope is not None:
        daily = dict(**binding, protocol='oha-daily-response-v1', grant_id=offer['grant_id'],
                     offer_sha256=hashlib.sha256(canonical(offer)).hexdigest(), scope=scope,
                     daily_recipient_key_id=uid(), daily_recipient_public=b64(
                         recipient.public_key().public_bytes_raw()))
        daily.update(modify or {})
        signer = Ed25519PrivateKey.generate() if other_signer else key
        daily['proof'] = b64(signer.sign(b'OHA-DAILY-DEVICE-v1\n' + canonical(daily)))
        nested = b64(canonical(daily))
    response = dict(protocol='oha-family-pair-v2', kind='device_response', invite_id=invite['invite_id'],
                    invite_sha256=hashlib.sha256(canonical(invite)).hexdigest(), **binding,
                    device_signing_public=b64(key.public_key().public_bytes_raw()), daily_response=nested)
    response['proof'] = b64(key.sign(b'OHA-FAMILY-DEVICE-v2\n' + canonical(response)))
    digest = hashlib.sha256(canonical(response)).digest()
    return dict(member_id=invite['member_id'], device_response=response,
                confirmation_code=f"{int.from_bytes(digest[:8], 'big') % 1000000:06d}")


@pytest.fixture
def connected(family, tmp_path, monkeypatch):
    w, app, local, admin, _, times = family
    relay = RelayEnvironment(w, tmp_path / 'relay', times, monkeypatch)
    def exchange(url, method, headers, body, **kwargs):
        return relay.exchange(url, method, headers, body)
    monkeypatch.setattr('health_server.mac_daily.exchange', exchange)
    monkeypatch.setattr('health_server.mac_relay.exchange', exchange)
    with w.read_snapshot() as db:
        params = dict(member_id=primary_member(db), device_display_name='Test Phone', daily_scope=SCOPE)
    return relay, params


@pytest.mark.parametrize('scope', [None, LIMITED, SCOPE])
def test_one_scan(family, connected, scope):
    w, app, local, admin, _, times = family
    relay, params = connected
    result = local.post(INVITE, headers=admin, json=params)
    assert result.status_code == 201
    created = result.json()
    envelope = json.loads(created['qr_payload'])
    invite = envelope['invite']
    assert invite['protocol'] == 'oha-family-pair-v2'
    assert set(invite['daily_offer']) == {'grant_id', 'scope', 'daily_signing_key_id', 'daily_signing_public'}
    assert invite['daily_offer']['scope'] == SCOPE
    request = reply(invite, scope)
    mailbox = created['mailbox_id']
    token, key = mailbox_keys(unb64(envelope['mailbox']['mailbox_secret']), mailbox)
    nonce, raw = os.urandom(12), canonical(request['device_response'])
    sealed = nonce + ChaCha20Poly1305(key).encrypt(nonce, raw, mailbox_aad(invite, mailbox))
    assert len(sealed) <= 2048
    data = dict(mailbox_id=mailbox, sealed_response=b64(sealed), response_sha256=hashlib.sha256(raw).hexdigest())
    headers = {'X-OHA-Mailbox-Token': b64(token)}
    assert relay.relay.post(RELAY_BOX + 'respond', headers=headers, json=data).status_code == 200
    read = local.get(MAC_BOX + mailbox, headers=admin).json()
    assert read['device_response'] == request['device_response']
    assert read['confirmation_code'] == request['confirmation_code']
    with w.read_snapshot() as db:
        assert not db.execute('SELECT 1 FROM mac_daily_grants').fetchone()
    request.update(mailbox_id=mailbox)
    for _ in range(2):
        assert local.post(ENROLL, headers=admin, json=request).json()['status'] == 'active'
    activation = relay.relay.post(RELAY_BOX + 'poll', headers=headers, json=dict(mailbox_id=mailbox)).json()
    assert activation['activation']['response_sha256'] == data['response_sha256']
    target = dict(device_id=invite['device_id'], pairing_epoch=invite['pairing_epoch'])
    def status():
        return local.post('/local/v2/daily/status', headers=admin, json=target).json()
    if scope is None:
        assert status()['status'] == 'disabled'
        with w.read_snapshot() as db:
            assert not db.execute('SELECT 1 FROM mac_daily_ops').fetchone()
        return
    assert status()['status'] == 'pending' and status()['scope'] == scope
    relay.drop_response = True
    app.family_admin.daily.cycle()
    assert status()['status'] == 'pending'
    times[0] += 10
    MacFamilyAdmin(w).daily.cycle()
    assert status()['status'] == 'active' and status()['scope'] == scope
    assert status()['grant_id'] == invite['daily_offer']['grant_id']


def test_refuse_invalid_scope_downgrade_wrong_key_and_expiry(family, connected):
    w, _, local, admin, _, times = family
    _, params = connected
    for invalid in (None, SCOPE | dict(days=61), LIMITED | dict(briefs=True),
                    SCOPE | dict(briefs=True, hide_scores=True)):
        assert local.post(INVITE, headers=admin, json=params | dict(daily_scope=invalid)).status_code == 400
    params['daily_scope'] = LIMITED
    invite = local.post(INVITE, headers=admin, json=params).json()['invite']
    old, code = device_response(invite, Ed25519PrivateKey.generate())
    good = reply(invite, LIMITED)
    wrong = '000000' if good['confirmation_code'] != '000000' else '111111'
    for request in [dict(device_response=old, confirmation_code=code, member_id=params['member_id']),
                    good | dict(confirmation_code=wrong), reply(invite, SCOPE),
                    reply(invite, LIMITED, other_signer=True),
                    reply(invite, LIMITED, modify=dict(offer_sha256='0' * 64)),
                    reply(invite, LIMITED, modify=dict(device_id=uid())),
                    reply(invite, LIMITED, modify=dict(daily_recipient_public=invite['recipient_public'])),
                    reply(invite, LIMITED, modify=dict(daily_recipient_public=b64(bytes(32))))]:
        assert local.post(ENROLL, headers=admin, json=request).status_code == 400
    times[0] += 600
    assert local.post(ENROLL, headers=admin, json=good).status_code == 409
    with w.read_snapshot() as db:
        assert not db.execute('SELECT 1 FROM mac_daily_grants').fetchone()
        assert not db.execute('SELECT 1 FROM rm3_admin_ops').fetchone()


@pytest.mark.parametrize('cancel', [True, False])
def test_offline_confirmation_recovered_after_deadline_or_revoked_before_activation(family, connected, cancel):
    w, _, local, admin, _, times = family
    relay, params = connected
    relay.offline = True
    created = local.post(INVITE, headers=admin, json=params).json()
    invite = created['invite']
    assert created['mailbox_id'] is None and json.loads(created['qr_payload']) == invite
    request = reply(invite, LIMITED)
    assert local.post(ENROLL, headers=admin, json=request).json()['status'] == 'pending'
    with w.read_snapshot() as db:
        assert db.execute('SELECT state FROM mac_daily_grants').fetchone()[0] == 'pairing'
        assert not db.execute('SELECT 1 FROM mac_daily_ops').fetchone()
    device = invite['device_id']
    if cancel:
        assert local.post(f'/local/v2/pairings/{device}/revoke', headers=admin,
                          json=dict(pairing_epoch=invite['pairing_epoch'])).status_code == 202
    times[0] += 601
    relay.offline = False
    restarted = MacFamilyAdmin(w)
    restarted.cycle()
    restarted.daily.cycle()
    with w.read_snapshot() as db:
        assert db.execute('SELECT state FROM mac_daily_grants').fetchone()[0] == ('revoked' if cancel else 'active')
        assert not db.execute('SELECT 1 FROM mac_daily_ops').fetchone()
    if cancel:
        again = local.post(INVITE, headers=admin, json=params | dict(device_id=device)).json()['invite']
        assert again['pairing_epoch'] != invite['pairing_epoch']
        assert local.post(ENROLL, headers=admin, json=reply(again, None)).json()['status'] == 'active'
        assert local.post('/local/v2/daily/status', headers=admin, json={
            'device_id': device, 'pairing_epoch': again['pairing_epoch']}).json()['status'] == 'disabled'


def test_daily_failure_does_not_block_a2_then_publishes_to_new_key(family, connected):
    from health_server.mac_daily import MacDailyPublisher
    from health_server.mac_relay import MacPuller, RelayClient, RelayUnavailable
    from health_server.relay_crypto import seal_batch, verify_receipt
    from health_server.relay_daily_crypto import open_daily
    from test_fm1_family_warehouse import fact_batch
    w, app, local, admin, _, times = family
    relay, params = connected
    invite = local.post(INVITE, headers=admin, json=params).json()['invite']
    key = Ed25519PrivateKey.generate()
    recipient = X25519PrivateKey.generate()
    request = reply(invite, key=key, recipient=recipient)
    assert local.post(ENROLL, headers=admin, json=request).json()['status'] == 'active'
    relay.reject_admin = 503
    assert app.family_admin.daily.cycle() > 0
    with w.read_snapshot() as db:
        pairing = w.pairing(db, invite['device_id'], invite['pairing_epoch'])
    phone = RelayClient(w.config.relay_origin, invite['upload_principal_id'], invite['upload_key_id'],
                        lambda: unb64(invite['upload_secret']), clock=w.clock)
    raw = seal_batch(fact_batch(invite['device_id'], 300), pairing, key)
    a1 = phone.request('POST', '/relay/v1/envelopes', raw)
    assert MacPuller(w).cycle() == 0
    a2 = phone.request('GET', '/relay/v1/envelopes/' + a1['envelope_id'])
    assert a2['status'] == 'committed'
    verify_receipt(canonical(a2['receipt']), raw, pairing)
    with pytest.raises(RelayUnavailable) as pending:
        phone.request('GET', '/relay/v1/daily/current')
    assert pending.value.status == 403
    relay.reject_admin = None
    times[0] += 10
    assert app.family_admin.daily.cycle() == 0
    assert MacDailyPublisher(w).cycle() == 0
    response = json.loads(unb64(request['device_response']['daily_response']))
    offer = invite['daily_offer']
    binding = {k: invite[k] for k in ('device_id', 'warehouse_id', 'pairing_epoch')}
    binding.update(grant_id=offer['grant_id'], daily_signing_key_id=offer['daily_signing_key_id'],
                   daily_recipient_key_id=response['daily_recipient_key_id'], policy_version=1)
    for slot in ('current', 'history'):
        obj = phone.request('GET', '/relay/v1/daily/' + slot)
        assert open_daily(canonical(obj), binding, unb64(offer['daily_signing_public']), recipient, slot, times[0])
