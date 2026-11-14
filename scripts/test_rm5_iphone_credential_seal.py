import hashlib
import json
from pathlib import Path
import sys

import pytest
from pyhpke import OpenError

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'services/health-server'))
from health_server.relay_crypto import ProtocolError, b64, canonical, decode_canonical, suite, unb64
from rm5_iphone_credential_seal import seal_credential

VECTOR = json.loads((ROOT/'fixtures/rm5_usb_credential_v1.json').read_text())
DOMAIN = b'OHA-RM5-USB-CREDENTIAL-HPKE-v1\n'


def open_envelope(raw):
    hpke = suite()
    obj = decode_canonical(raw, 1024)
    assert set(obj) == {'header', 'enc', 'ciphertext'}
    aad = canonical(obj['header'])
    recipient = hpke.create_recipient_context(
        unb64(obj['enc'], 32), hpke.kem.deserialize_private_key(unb64(VECTOR['recipient_private'], 32)),
        info=DOMAIN + aad,
    )
    return recipient.open(unb64(obj['ciphertext'], 48), aad)


def test_shared_vector_decrypts_and_fresh_sealing_reuses_no_encapsulation():
    header = VECTOR['header']
    credential = unb64(VECTOR['credential'], 32)
    fixture = VECTOR['envelope'].encode()
    assert open_envelope(fixture) == credential
    assert header['enrollment_sha256'] == hashlib.sha256(canonical(VECTOR['enrollment'])).hexdigest()
    fresh = seal_credential(header, VECTOR['recipient_public'], credential)
    assert open_envelope(fresh) == credential
    assert decode_canonical(fresh)['enc'] != decode_canonical(fixture)['enc']
    assert VECTOR['credential'].encode() not in fresh and credential not in fresh


@pytest.mark.parametrize('field,new',[
    ('session', '14ad51e8-2748-44f2-8a51-c8b1015b0da5'),
    ('build_id', 'd1262bfc-89a8-447f-a4dc-88d729cb3adb'),
    ('enrollment_sha256', '0'*64),
    ('expires_at', VECTOR['header']['expires_at'] + 1),
])
def test_mutating_valid_bound_header_breaks_ciphertext(field,new):
    envelope = json.loads(VECTOR['envelope'])
    envelope['header'][field] = new
    with pytest.raises(OpenError):
        open_envelope(canonical(envelope))


@pytest.mark.parametrize('change',[
    {'protocol':'oha-relay-result-v1'},
    {'session':'bad-session'},
    {'build_id':'FB44F0A7-9817-44DF-B33B-B73B5AF11F86'},
    {'enrollment_sha256':'F'*64},
    {'expires_at':True},
    {'expires_at':1800000060.0},
    {'expires_at':0},
    {'expires_at':2**53},
    {'unknown':'anything'},
])
def test_wrong_or_extra_header_fields_fail_closed(change):
    with pytest.raises(ProtocolError):
        seal_credential(VECTOR['header'] | change, VECTOR['recipient_public'], bytes(32))


@pytest.mark.parametrize('public,credential',[
    (VECTOR['recipient_public'] + '=', bytes(32)),
    (VECTOR['recipient_public'], bytes(31)),
    (VECTOR['recipient_public'], VECTOR['credential']),
    (b64(bytes(32)), bytes(32)),
])
def test_invalid_credential_or_recipient_rejected_without_plaintext(public,credential):
    with pytest.raises(ProtocolError, match='invalid|encryption failed'):
        seal_credential(VECTOR['header'], public, credential)
