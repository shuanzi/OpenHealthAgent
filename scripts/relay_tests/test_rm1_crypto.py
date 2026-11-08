"""RM1 uses public, synthetic inputs only; never imports a real warehouse."""
import json
import uuid

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from health_server.relay_crypto import (
    Pairing, ProtocolError, canonical, decode_canonical, seal_batch,
    open_envelope, verify_envelope, sign_receipt, verify_receipt,
)


def setup_keys():
    device = ed25519.Ed25519PrivateKey.generate()
    recipient = x25519.X25519PrivateKey.generate()
    receipt = ed25519.Ed25519PrivateKey.generate()
    pairing = Pairing(*[str(uuid.uuid4()) for _ in range(6)],
        recipient.public_key().public_bytes_raw(), device.public_key().public_bytes_raw(),
        receipt.public_key().public_bytes_raw())
    batch = {'device_id': pairing.device_id, 'batch_id': str(uuid.uuid4()),
        'sent_at': '2026-01-01T00:00:00Z', 'source': 'synthetic-rm1', 'samples': []}
    return pairing, device, recipient, receipt, batch


def test_two_confirmations_and_random_encapsulation():
    p,d,k,r,b = setup_keys()
    first = seal_batch(b,p,d)
    second = seal_batch(b,p,d)
    assert json.loads(first)['enc'] != json.loads(second)['enc']
    assert open_envelope(first,p,k)['batch'] == b
    receipt = sign_receipt(first,p,r,str(uuid.uuid4()))
    verify_receipt(receipt,first,p)
    with pytest.raises(ProtocolError):
        verify_receipt(receipt,second,p)
    with pytest.raises(ProtocolError):
        verify_receipt(canonical({'status':'queued'}),first,p)


@pytest.mark.parametrize('location', ['header','ciphertext','signature','enc','protocol','unknown'])
def test_envelope_tampering(location):
    p,d,k,r,b = setup_keys()
    env = json.loads(seal_batch(b,p,d))
    if location == 'header': env['header']['warehouse_id'] = str(uuid.uuid4())
    elif location == 'protocol': env['header']['protocol'] = 'oha-relay-v0'
    elif location == 'unknown': env['extra'] = 'unexpected'
    else: env[location] = ('B' if env[location][0]=='A' else 'A') + env[location][1:]
    with pytest.raises(ProtocolError): open_envelope(canonical(env),p,k)


def test_wrong_key_revocation_and_conflicting_inner_identity():
    from dataclasses import replace
    p,d,k,r,b = setup_keys()
    env = seal_batch(b,p,d)
    with pytest.raises(ProtocolError): open_envelope(env,p,x25519.X25519PrivateKey.generate())
    with pytest.raises(ProtocolError): verify_envelope(env,replace(p,revoked=True))
    with pytest.raises(ProtocolError): seal_batch(b,p,ed25519.Ed25519PrivateKey.generate())
    with pytest.raises(ProtocolError): seal_batch(b | {'device_id':str(uuid.uuid4())},p,d)
    with pytest.raises(ProtocolError): verify_envelope(env,replace(p,pairing_epoch=str(uuid.uuid4())))


@pytest.mark.parametrize('field', ['warehouse_id','device_id','batch_id','pairing_epoch','envelope_id',
                                 'envelope_sha256','receipt_key_id','commit_id','status','protocol'])
def test_receipt_tampering_cannot_release_outbox(field):
    p,d,k,r,b = setup_keys()
    env = seal_batch(b,p,d)
    receipt = json.loads(sign_receipt(env,p,r,str(uuid.uuid4())))
    receipt[field] = str(uuid.uuid4())
    with pytest.raises(ProtocolError): verify_receipt(canonical(receipt),env,p)


@pytest.mark.parametrize('raw', [b'{"a":1,"a":2}', b'{ "a":1}', b'{"a":NaN}', b'{"a":-0}',
                               b'{"a":"\\ud800"}', b'{"a":1e9999}', b'[]', b'\xff'])
def test_strict_canonical_wire(raw):
    with pytest.raises(ProtocolError): decode_canonical(raw)


def test_jcs_numeric_unicode_and_utf16_order():
    value = {'\U0001f600':1,'\ue000':2,'a':1e-7,'b':1e20,'c':-0.0,'d':'\n/é'}
    assert canonical(value) == ('{"a":1e-7,"b":100000000000000000000,"c":0,"d":"\\n/é",'
                                '"😀":1,"\ue000":2}').encode()


def test_jcs_binary64_integer_spelling_round_trip():
    raw=canonical({'large':1e20,'edge':float(2**53)})
    assert canonical(decode_canonical(raw))==raw
    with pytest.raises(ProtocolError):decode_canonical(b'{"n":9007199254740993}')


def test_pairing_rejects_reused_signing_key():
    from dataclasses import replace
    p,d,k,r,b = setup_keys()
    with pytest.raises(ProtocolError):
        replace(p,receipt_public=p.device_public).validate()


@pytest.mark.parametrize('hex_y', [
    '00'*32, '01'+'00'*31,
    '26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05',
    'c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a',
    *[prefix+'ff'*30+'7f' for prefix in ['ec','ed','ee','ef','ff']],
])
def test_pairing_rejects_small_order_and_noncanonical_signing_keys(hex_y):
    from dataclasses import replace
    p,*_ = setup_keys()
    for sign in [0,128]:
        key=bytearray.fromhex(hex_y); key[-1]|=sign
        for field in ['device_public','receipt_public']:
            with pytest.raises(ProtocolError): replace(p,**{field:bytes(key)}).validate()
