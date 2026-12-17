"""Device-scoped daily envelopes. No I/O or key discovery."""
import hashlib
import re

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519

from .relay_crypto import (MAX_SAFE_INTEGER, SUITE, ProtocolError, b64, canonical,
                           decode_canonical, suite, unb64, valid_uuid, validate_signing_public)

TTL = {'current': 48*3600, 'history': 72*3600}
WIRE = {'current': 48*1024, 'history': 704*1024}
PLAIN = {'current': 32*1024, 'history': 512*1024}
MAX_PUBLISH = 768*1024
IDS = ('warehouse_id', 'device_id', 'pairing_epoch', 'grant_id',
       'daily_signing_key_id', 'daily_recipient_key_id')
DOMAIN = b'OHA-DAILY-ENVELOPE-v1\n'
INFO = b'OHA-DAILY-HPKE-v1\n'
GROUPS = {'activity', 'heart', 'body', 'sleep', 'optionalEnhanced'}


class DailySizeError(ProtocolError):
    pass


def integer(n):
    if type(n) is not int or not 0 < n <= MAX_SAFE_INTEGER:
        raise ProtocolError('invalid daily integer')
    return n


def validate_scope(scope):
    if (not isinstance(scope, dict) or set(scope) != {'groups', 'days', 'briefs', 'hide_scores'}
            or not isinstance(scope['groups'], list) or not scope['groups']
            or not all(isinstance(g, str) and g in GROUPS for g in scope['groups'])
            or scope['groups'] != sorted(set(scope['groups']))
            or integer(scope['days']) > 60 or type(scope['briefs']) is not bool
            or type(scope['hide_scores']) is not bool):
        raise ProtocolError('invalid daily scope')
    return scope


def history_reference(history_raw):
    header = decode_canonical(history_raw, WIRE['history']).get('header')
    if not isinstance(header, dict) or header.get('slot') != 'history':
        raise ProtocolError('invalid history')
    return dict(revision=integer(header.get('revision')), sha256=hashlib.sha256(history_raw).hexdigest())


def _check(header, binding, slot, now):
    if (slot not in TTL or not isinstance(header, dict)
            or set(binding) != {*IDS, 'policy_version'}
            or set(header) != set(binding) | {'protocol', 'suite', 'slot', 'revision', 'issued_at',
                                             'expires_at', 'history_ref'}
            or header['protocol'] != 'oha-daily-v1' or header['suite'] != SUITE or header['slot'] != slot
            or not all(valid_uuid(header[k]) == binding[k] for k in IDS)
            or header['daily_recipient_key_id'] == header['daily_signing_key_id']
            or integer(header['policy_version']) != integer(binding['policy_version'])
            or not 0 < integer(header['expires_at']) - integer(header['issued_at']) <= TTL[slot]
            or header['issued_at'] > now+300 or now >= header['expires_at']):
        raise ProtocolError('invalid daily binding or expiry')
    integer(header['revision'])
    ref = header['history_ref']
    if ref is not None:
        if (slot != 'current' or not isinstance(ref, dict) or set(ref) != {'revision','sha256'}
                or not isinstance(ref['sha256'], str) or not re.fullmatch('[0-9a-f]{64}', ref['sha256'])):
            raise ProtocolError('invalid daily reference')
        integer(ref['revision'])


def verify_daily(raw, binding, signing_public, slot, now):
    """Relay verifies metadata and ciphertext only, against an active local grant."""
    envelope = decode_canonical(raw, WIRE[slot])
    if set(envelope) != {'header','enc','ciphertext','signature'}:
        raise ProtocolError('invalid daily envelope')
    _check(envelope['header'], binding, slot, now)
    validate_signing_public(signing_public)
    unb64(envelope['enc'], 32)
    if not 16 <= len(unb64(envelope['ciphertext'])) <= PLAIN[slot]+16:
        raise DailySizeError('invalid daily size')
    signature = unb64(envelope.pop('signature'), 64)
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(signing_public).verify(signature, DOMAIN+canonical(envelope))
    except InvalidSignature:
        raise ProtocolError('invalid daily signature') from None
    return envelope['header']


def seal_daily(projection, binding, recipient_public, sign, *, slot, revision, issued_at, history_ref=None):
    header = dict(binding, protocol='oha-daily-v1', suite=SUITE, slot=slot, revision=revision,
                  issued_at=issued_at, expires_at=integer(issued_at)+TTL[slot], history_ref=history_ref)
    _check(header, binding, slot, issued_at)
    plain = canonical(projection)
    if len(plain) > PLAIN[slot]:
        raise DailySizeError('daily plaintext too large')
    aad = canonical(header)
    ctx = suite()
    try:
        enc, sender = ctx.create_sender_context(ctx.kem.deserialize_public_key(recipient_public), info=INFO+aad)
        unsigned = dict(header=header, enc=b64(enc), ciphertext=b64(sender.seal(plain, aad)))
    except Exception:
        raise ProtocolError('daily encryption failed') from None
    raw = canonical(dict(unsigned, signature=b64(sign(DOMAIN+canonical(unsigned)))))
    if len(raw) > WIRE[slot]:
        raise DailySizeError('daily ciphertext too large')
    return raw


def open_daily(raw, binding, signing_public, recipient, slot, now):
    header = verify_daily(raw, binding, signing_public, slot, now)
    envelope = decode_canonical(raw, WIRE[slot])
    aad = canonical(header)
    ctx = suite()
    try:
        receiver = ctx.create_recipient_context(unb64(envelope['enc'], 32),
            ctx.kem.deserialize_private_key(recipient.private_bytes_raw()), info=INFO+aad)
        plain = receiver.open(unb64(envelope['ciphertext']), aad)
    except Exception:
        raise ProtocolError('daily decryption failed') from None
    return decode_canonical(plain, PLAIN[slot])
