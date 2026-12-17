import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from health_server.relay_daily_crypto import (DailySizeError, history_reference, open_daily,
                                        seal_daily, validate_scope, verify_daily)
from health_server.relay_crypto import ProtocolError, canonical, unb64

V = json.loads((Path(__file__).resolve().parents[2] / 'fixtures/daily_display_v1.json').read_text())


def test_contract_vectors():
    now = V['now']
    key = x25519.X25519PrivateKey.from_private_bytes(unb64(V['synthetic_recipient']))
    signer = unb64(V['signing_public'])
    raw = canonical(V['current'])
    for offset in V['valid_offsets']:
        assert open_daily(raw, V['binding'], signer, key, 'current', now+offset) == V['day']
    for offset in V['expired_offsets']:
        with pytest.raises(ProtocolError):
            verify_daily(raw, V['binding'], signer, 'current', now+offset)
    assert V['current']['header']['history_ref'] == history_reference(canonical(V['history']))
    for slot in ('history', 'current'):
        blob = canonical(V[slot])
        assert verify_daily(blob, V['binding'], signer, slot, now)['revision'] == 1
        for name in V['binding']:
            with pytest.raises(ProtocolError):
                verify_daily(blob, {**V['binding'], name: V['now']}, signer, slot, now)
        with pytest.raises(ProtocolError):
            verify_daily(blob, V['binding'], signer, slot, now-301)
        with pytest.raises(ProtocolError):
            verify_daily(canonical(dict(V[slot], enc=V['signing_public'])), V['binding'], signer, slot, now)
        with pytest.raises(ProtocolError):
            open_daily(blob, V['binding'], signer, x25519.X25519PrivateKey.generate(), slot, now)
        with pytest.raises(ProtocolError):
            verify_daily(blob+b' ', V['binding'], signer, slot, now)


def test_size_and_scope():
    assert validate_scope(V['day']['scope']) == V['day']['scope']
    for patch in [dict(days=True), dict(days=0), dict(days=61), dict(briefs=1), dict(groups=[]),
                  dict(groups=['body','body']), dict(groups=['other']), dict(extra='yes')]:
        with pytest.raises(ProtocolError):
            validate_scope(V['day']['scope'] | patch)
    with pytest.raises(DailySizeError):
        seal_daily({'oversize':'X'*32768}, V['binding'], unb64(V['signing_public']),
                   ed25519.Ed25519PrivateKey.generate().sign, slot='current', revision=1, issued_at=V['now'])


def test_signed_invalid_lifetimes():
    public = unb64(V['invalid_signing_public'])
    signer = ed25519.Ed25519PublicKey.from_public_bytes(public)
    for slot in ('current','history'):
        envelopes = V['invalid_envelopes'][slot]
        assert len(envelopes) == len(V['invalid_ttls'][slot])
        for item,ttl in zip(envelopes,V['invalid_ttls'][slot]):
            unsigned = item.copy()
            sig = unb64(unsigned.pop('signature'))
            signer.verify(sig,b'OHA-DAILY-ENVELOPE-v1\n'+canonical(unsigned))
            assert item['header']['expires_at'] == V['now'] + ttl
            with pytest.raises(ProtocolError,match='binding or expiry'):
                verify_daily(canonical(item),V['binding'],public,slot,V['now']-2)
