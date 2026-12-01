"""Relay v1 cryptography. No I/O, key discovery, logging, or plaintext fallback.

This module is optional: install the relay dependency lock explicitly. Production
callers must load trusted Pairing records locally, never from an envelope.
"""
from dataclasses import dataclass, field
import base64
from datetime import date
import hashlib
import json
import re
import uuid

import rfc8785
from cryptography.hazmat.primitives.asymmetric import ed25519
from pyhpke import AEADId, CipherSuite, KDFId, KEMId

PROTOCOL = 'oha-relay-v1'
SUITE = 'x25519-hkdf-sha256-chacha20poly1305'
ENVELOPE_DOMAIN = b'OHA-RELAY-ENVELOPE-v1\n'
RECEIPT_DOMAIN = b'OHA-RELAY-RECEIPT-v1\n'
HPKE_DOMAIN = b'OHA-RELAY-HPKE-v1\n'
MAX_BODY = 1024 * 1024
MAX_PLAINTEXT = 512 * 1024
MAX_RECEIPT = 8192
MAX_RESULT = 8192
RESULT_TTL = 72 * 3600
RESULT_PROTOCOL = 'oha-relay-result-v1'
RESULT_HPKE_DOMAIN = b'OHA-RELAY-RESULT-HPKE-v1\n'
RESULT_ENVELOPE_DOMAIN = b'OHA-RELAY-RESULT-ENVELOPE-v1\n'
RESULT_SCOPE = ('warehouse_id', 'device_id', 'pairing_epoch')
RESULT_KEYS = ('result_recipient_key_id', 'result_signing_key_id')
RESULT_BINDING = (*RESULT_SCOPE, 'envelope_id', 'batch_id', 'commit_id', 'envelope_sha256')
RESULT_HEADER_FIELDS = set(RESULT_SCOPE + RESULT_KEYS) | {'protocol', 'suite', 'envelope_id', 'expires_at'}
RESULT_ENVELOPE_FIELDS = {'header', 'enc', 'ciphertext', 'signature'}
RESULT_BODY_FIELDS = set(RESULT_BINDING) | {'completed_at', 'daily_metrics'}
MAX_SAFE_INTEGER = 2**53 - 1
BINDING_FIELDS = ('warehouse_id', 'device_id', 'pairing_epoch', 'recipient_key_id', 'device_signing_key_id')
HEADER_FIELDS = set(BINDING_FIELDS) | {'protocol','suite','batch_id','envelope_id'}
RECEIPT_FIELDS = {'protocol','status','warehouse_id','device_id','pairing_epoch','batch_id',
                  'envelope_id','envelope_sha256','receipt_key_id','commit_id'}


class ProtocolError(ValueError):
    """Redacted protocol error; never includes payload or key material."""


@dataclass(frozen=True)
class Pairing:
    warehouse_id: str
    device_id: str
    pairing_epoch: str
    recipient_key_id: str
    device_signing_key_id: str
    receipt_key_id: str
    recipient_public: bytes = field(repr=False)
    device_public: bytes = field(repr=False)
    receipt_public: bytes = field(repr=False)
    revoked: bool = False
    result_recipient_key_id: str | None = None
    result_signing_key_id: str | None = None
    result_recipient_public: bytes | None = field(default=None, repr=False)
    result_signing_public: bytes | None = field(default=None, repr=False)

    @property
    def supports_results(self):
        return self.result_recipient_key_id is not None

    def validate(self):
        if self.revoked:
            raise ProtocolError('pairing unavailable')
        for name in (*BINDING_FIELDS, 'receipt_key_id'):
            valid_uuid(getattr(self,name))
        if any(not isinstance(k,bytes) or len(k)!=32 for k in
               (self.recipient_public,self.device_public,self.receipt_public)):
            raise ProtocolError('invalid public key')
        if self.device_public == self.receipt_public:
            raise ProtocolError('signing keys must be independent')
        validate_signing_public(self.device_public)
        validate_signing_public(self.receipt_public)
        result_fields = (self.result_recipient_key_id, self.result_signing_key_id,
                         self.result_recipient_public, self.result_signing_public)
        if all(value is None for value in result_fields):
            return
        for name in RESULT_KEYS:
            valid_uuid(getattr(self, name))
        if len({self.recipient_key_id, self.device_signing_key_id, self.receipt_key_id,
                self.result_recipient_key_id, self.result_signing_key_id}) != 5:
            raise ProtocolError('key purposes must be independent')
        validate_signing_public(self.result_signing_public)
        original_keys = {self.recipient_public, self.device_public, self.receipt_public}
        if (not isinstance(self.result_recipient_public, bytes)
                or len(self.result_recipient_public) != 32
                or self.result_recipient_public in original_keys
                or self.result_signing_public in original_keys
                or self.result_recipient_public == self.result_signing_public):
            raise ProtocolError('result keys must be independent')


# RFC 9381 section 5.4.5: the five y coordinates of the eight small-order
# points. Masking the sign bit covers both signs; RFC 8032 requires y < p.
# This is an encoding/small-order guard, not a replacement for library Ed25519
# verification or a general subgroup-membership API for untrusted registration.
_SMALL_ORDER_Y = {
    0, 1, 2**255 - 20,
    int.from_bytes(bytes.fromhex('26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05'), 'little'),
    int.from_bytes(bytes.fromhex('c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a'), 'little'),
}


def validate_signing_public(key):
    if not isinstance(key, bytes) or len(key) != 32:
        raise ProtocolError('invalid signing public key')
    y = int.from_bytes(key, 'little') & (2**255 - 1)
    if y >= 2**255 - 19 or y in _SMALL_ORDER_Y:
        raise ProtocolError('invalid signing public key')


def valid_uuid(value):
    try:
        if not isinstance(value,str) or str(uuid.UUID(value)) != value:
            raise ValueError()
    except (ValueError,AttributeError):
        raise ProtocolError('invalid identifier') from None
    return value


def canonical(value):
    try:
        return rfc8785.dumps(value)
    except (ValueError,TypeError,RecursionError):
        raise ProtocolError('invalid canonical JSON') from None


def decode_canonical(raw, limit=MAX_BODY):
    if not isinstance(raw,bytes) or len(raw)>limit:
        raise ProtocolError('invalid body size')
    def pairs(items):
        obj = {}
        for key,value in items:
            if key in obj:
                raise ProtocolError('duplicate JSON key')
            obj[key]=value
        return obj
    try:
        # JSON uses IEEE-754 numbers. Keep small control integers, parse larger
        # canonical numeric spellings as binary64 (e.g. the JCS output for 1e20).
        def number(text):
            integer=int(text)
            return integer if abs(integer)<=2**53-1 else float(text)
        obj=json.loads(raw.decode('utf8'),object_pairs_hook=pairs,parse_int=number)
        if not isinstance(obj,dict) or canonical(obj)!=raw:
            raise ValueError()
        return obj
    except (ValueError,UnicodeError,TypeError,RecursionError):
        raise ProtocolError('noncanonical JSON') from None


def decode_object(raw, limit):
    """Strict JSON object whose signature, if present, covers its JCS form."""
    if not isinstance(raw,bytes) or len(raw)>limit:
        raise ProtocolError('invalid body size')

    def pairs(items):
        result={}
        for key,value in items:
            if key in result:
                raise ProtocolError('duplicate JSON key')
            result[key]=value
        return result

    try:
        result=json.loads(raw.decode('utf-8'),object_pairs_hook=pairs)
        if not isinstance(result,dict):
            raise ValueError()
        canonical(result)
        return result
    except (ValueError,UnicodeError,RecursionError):
        raise ProtocolError('invalid JSON') from None


RELAY_ADMIN_DOMAIN=b'OHA-RELAY-ADMIN-v1\n'
RELAY_ADMIN_PROTOCOL='oha-relay-admin-v1'
ADMIN_COMMON={'protocol','action','request_id','nonce','issued_at','warehouse_id','device_id','pairing_epoch'}
ADMIN_ENROLL={'device_signing_key_id','device_signing_public','upload_principal_id','upload_key_id','upload_secret'}


def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b'=').decode('ascii')


def unb64(value,length=None):
    try:
        if not isinstance(value,str) or not re.fullmatch(r'[A-Za-z0-9_-]+',value):
            raise ValueError()
        raw=base64.urlsafe_b64decode(value+'='*((-len(value))%4))
        if b64(raw)!=value or (length is not None and len(raw)!=length):
            raise ValueError()
        return raw
    except (ValueError,TypeError):
        raise ProtocolError('invalid binary encoding') from None


def suite():
    return CipherSuite.new(KEMId.DHKEM_X25519_HKDF_SHA256,KDFId.HKDF_SHA256,AEADId.CHACHA20_POLY1305)


def verify_envelope(raw, pairing):
    pairing.validate()
    env=decode_canonical(raw)
    if set(env)!={'header','enc','ciphertext','signature'}:
        raise ProtocolError('invalid envelope fields')
    h=env['header']
    if not isinstance(h,dict) or set(h)!=HEADER_FIELDS or h.get('protocol')!=PROTOCOL or h.get('suite')!=SUITE:
        raise ProtocolError('unsupported envelope')
    for name in BINDING_FIELDS:
        if h[name]!=getattr(pairing,name):
            raise ProtocolError('pairing mismatch')
    valid_uuid(h['batch_id']); valid_uuid(h['envelope_id'])
    unb64(env['enc'],32)
    if not 16 <= len(unb64(env['ciphertext'])) <= MAX_PLAINTEXT+16:
        raise ProtocolError('invalid ciphertext size')
    signature=unb64(env['signature'],64)
    unsigned={k:v for k,v in env.items() if k!='signature'}
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(pairing.device_public).verify(signature,ENVELOPE_DOMAIN+canonical(unsigned))
    except Exception:
        raise ProtocolError('invalid device signature') from None
    return env


def seal_batch(batch, pairing, signing_key, *, envelope_id=None):
    pairing.validate()
    if not isinstance(batch,dict) or batch.get('device_id')!=pairing.device_id:
        raise ProtocolError('batch identity mismatch')
    valid_uuid(batch.get('batch_id'))
    if signing_key.public_key().public_bytes_raw()!=pairing.device_public:
        raise ProtocolError('signing identity mismatch')
    h={name:getattr(pairing,name) for name in BINDING_FIELDS}
    h.update(protocol=PROTOCOL,suite=SUITE,batch_id=batch['batch_id'],
             envelope_id=valid_uuid(envelope_id) if envelope_id is not None else str(uuid.uuid4()))
    plaintext=canonical({**{name:h[name] for name in ('warehouse_id','device_id','pairing_epoch','batch_id')},'batch':batch})
    if len(plaintext)>MAX_PLAINTEXT:
        raise ProtocolError('plaintext too large')
    ctx=suite()
    enc,sender=ctx.create_sender_context(ctx.kem.deserialize_public_key(pairing.recipient_public),info=HPKE_DOMAIN+canonical(h))
    env={'header':h,'enc':b64(enc),'ciphertext':b64(sender.seal(plaintext,canonical(h)))}
    env['signature']=b64(signing_key.sign(ENVELOPE_DOMAIN+canonical(env)))
    raw=canonical(env)
    verify_envelope(raw,pairing)
    return raw


def open_envelope(raw, pairing, decryption_key):
    env=verify_envelope(raw,pairing)
    if decryption_key.public_key().public_bytes_raw()!=pairing.recipient_public:
        raise ProtocolError('recipient identity mismatch')
    ctx=suite()
    try:
        receiver=ctx.create_recipient_context(unb64(env['enc'],32),
            ctx.kem.deserialize_private_key(decryption_key.private_bytes_raw()),
            info=HPKE_DOMAIN+canonical(env['header']))
        body=decode_canonical(receiver.open(unb64(env['ciphertext']),canonical(env['header'])),MAX_PLAINTEXT)
    except Exception:
        raise ProtocolError('envelope decryption failed') from None
    if set(body)!={'warehouse_id','device_id','pairing_epoch','batch_id','batch'}:
        raise ProtocolError('invalid plaintext fields')
    h=env['header']
    if (any(body[n]!=h[n] for n in ('warehouse_id','device_id','pairing_epoch','batch_id'))
        or not isinstance(body['batch'],dict)
        or body['batch'].get('batch_id')!=h['batch_id']
        or body['batch'].get('device_id')!=h['device_id']):
        raise ProtocolError('plaintext identity mismatch')
    return body


def receipt_binding(raw,pairing):
    h=verify_envelope(raw,pairing)['header']
    return {**{k:h[k] for k in ('warehouse_id','device_id','pairing_epoch','batch_id','envelope_id')},
            'envelope_sha256':hashlib.sha256(raw).hexdigest(),'receipt_key_id':pairing.receipt_key_id,
            'protocol':'oha-relay-receipt-v1','status':'durably_committed'}


def sign_receipt(raw,pairing,signing_key,commit_id):
    # The trusted ingestion transaction, not this cryptographic primitive, owns commit timing.
    body=receipt_binding(raw,pairing) | {'commit_id':valid_uuid(commit_id)}
    if signing_key.public_key().public_bytes_raw()!=pairing.receipt_public:
        raise ProtocolError('receipt signing identity mismatch')
    return canonical(body | {'signature':b64(signing_key.sign(RECEIPT_DOMAIN+canonical(body)))})


def verify_receipt(receipt,raw,pairing):
    obj=decode_canonical(receipt,MAX_RECEIPT)
    if set(obj)!=RECEIPT_FIELDS|{'signature'}:
        raise ProtocolError('invalid receipt fields')
    expected=receipt_binding(raw,pairing)
    if any(obj[k]!=v for k,v in expected.items()):
        raise ProtocolError('receipt binding mismatch')
    valid_uuid(obj['commit_id'])
    body={k:v for k,v in obj.items() if k!='signature'}
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(pairing.receipt_public).verify(
            unb64(obj['signature'],64),RECEIPT_DOMAIN+canonical(body))
    except Exception:
        raise ProtocolError('invalid receipt signature') from None
    return body


def _result_integer(value, minimum=1):
    if type(value) is not int or not minimum <= value <= MAX_SAFE_INTEGER:
        raise ProtocolError('invalid result integer')
    return value


def _validate_result_body(body, header, binding):
    if set(body) != RESULT_BODY_FIELDS:
        raise ProtocolError('invalid result fields')
    if any(body[k] != binding[k] for k in RESULT_BINDING):
        raise ProtocolError('result binding mismatch')
    if any(body[k] != header[k] for k in (*RESULT_SCOPE, 'envelope_id')):
        raise ProtocolError('result header mismatch')
    for k in RESULT_BINDING[:-1]:
        valid_uuid(body[k])
    digest = body['envelope_sha256']
    if not isinstance(digest, str) or not re.fullmatch(r'[0-9a-f]{64}', digest):
        raise ProtocolError('invalid result digest')
    if _result_integer(body['completed_at']) > header['expires_at']:
        raise ProtocolError('invalid result completion time')
    rows = body['daily_metrics']
    if not isinstance(rows, list) or len(rows) > 7:
        raise ProtocolError('invalid result daily metrics')
    previous = ''
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'date', 'steps_x100', 'sleep_centi_hours'}:
            raise ProtocolError('invalid result daily metrics')
        day = row['date']
        if not isinstance(day, str) or not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', day) or day <= previous:
            raise ProtocolError('invalid result date')
        try:
            date.fromisoformat(day)
        except ValueError:
            raise ProtocolError('invalid result date') from None
        previous = day
        for metric in ('steps_x100', 'sleep_centi_hours'):
            if row[metric] is not None:
                _result_integer(row[metric], minimum=0)


def _result_pairing(pairing):
    pairing.validate()
    if not pairing.supports_results:
        raise ProtocolError('result pairing required')
    return {k: getattr(pairing, k) for k in (*RESULT_SCOPE, *RESULT_KEYS)}


def verify_result(raw, pairing):
    """Verify the relay-visible header and signature without decrypting."""
    expected = _result_pairing(pairing)
    envelope = decode_canonical(raw, MAX_RESULT)
    if set(envelope) != RESULT_ENVELOPE_FIELDS:
        raise ProtocolError('invalid result envelope fields')
    header = envelope['header']
    if (not isinstance(header, dict) or set(header) != RESULT_HEADER_FIELDS
            or header['protocol'] != RESULT_PROTOCOL or header['suite'] != SUITE):
        raise ProtocolError('invalid result header')
    if any(header[k] != value for k, value in expected.items()):
        raise ProtocolError('result pairing mismatch')
    _result_integer(header['expires_at'])
    valid_uuid(header['envelope_id'])
    unb64(envelope['enc'], 32)
    if len(unb64(envelope['ciphertext'])) < 16:
        raise ProtocolError('invalid result ciphertext size')
    unsigned = {k: v for k, v in envelope.items() if k != 'signature'}
    try:
        ed25519.Ed25519PublicKey.from_public_bytes(pairing.result_signing_public).verify(
            unb64(envelope['signature'], 64), RESULT_ENVELOPE_DOMAIN + canonical(unsigned))
    except Exception:
        raise ProtocolError('invalid result signature') from None
    return envelope


def seal_result(receipt, completed_at, daily_metrics, pairing, sign, *, expires_at):
    """Seal one result from the original complete signed A2."""
    ids = _result_pairing(pairing)
    if (not isinstance(receipt, dict) or set(receipt) != RECEIPT_FIELDS | {'signature'}
            or receipt['protocol'] != 'oha-relay-receipt-v1' or receipt['status'] != 'durably_committed'
            or receipt['receipt_key_id'] != pairing.receipt_key_id
            or any(receipt[k] != ids[k] for k in RESULT_SCOPE)):
        raise ProtocolError('invalid result receipt')
    try:
        unsigned_receipt = {k: v for k, v in receipt.items() if k != 'signature'}
        ed25519.Ed25519PublicKey.from_public_bytes(pairing.receipt_public).verify(
            unb64(receipt['signature'], 64), RECEIPT_DOMAIN + canonical(unsigned_receipt))
    except Exception:
        raise ProtocolError('invalid result receipt signature') from None
    header = dict(ids, protocol=RESULT_PROTOCOL, suite=SUITE, envelope_id=receipt['envelope_id'],
                  expires_at=_result_integer(expires_at))
    body = {**{k: receipt[k] for k in RESULT_BINDING}, 'completed_at': completed_at,
            'daily_metrics': daily_metrics}
    _validate_result_body(body, header, receipt)
    ctx = suite()
    header_bytes = canonical(header)
    try:
        enc, sender = ctx.create_sender_context(ctx.kem.deserialize_public_key(pairing.result_recipient_public),
                                                 info=RESULT_HPKE_DOMAIN + header_bytes)
        ciphertext = sender.seal(canonical(body), header_bytes)
    except Exception:
        raise ProtocolError('result encryption failed') from None
    envelope = {'header': header, 'enc': b64(enc), 'ciphertext': b64(ciphertext)}
    preimage = RESULT_ENVELOPE_DOMAIN + canonical(envelope)
    if len(preimage) > MAX_RESULT:
        raise ProtocolError('result too large')
    signer = sign if callable(sign) else sign.sign
    envelope['signature'] = b64(signer(preimage))
    raw = canonical(envelope)
    verify_result(raw, pairing)
    return raw


def open_result(raw, pairing, decryption_key, binding, *, now):
    envelope = verify_result(raw, pairing)
    header = envelope['header']
    if header['expires_at'] <= now:
        raise ProtocolError('result expired')
    if decryption_key.public_key().public_bytes_raw() != pairing.result_recipient_public:
        raise ProtocolError('result recipient mismatch')
    ctx = suite()
    header_bytes = canonical(header)
    try:
        receiver = ctx.create_recipient_context(unb64(envelope['enc'], 32),
            ctx.kem.deserialize_private_key(decryption_key.private_bytes_raw()),
            info=RESULT_HPKE_DOMAIN + header_bytes)
        body = decode_canonical(receiver.open(unb64(envelope['ciphertext']), header_bytes), MAX_RESULT)
    except Exception:
        raise ProtocolError('result decryption failed') from None
    _validate_result_body(body, header, binding)
    return body
