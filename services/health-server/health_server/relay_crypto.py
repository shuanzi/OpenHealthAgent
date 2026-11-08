"""Relay v1 cryptography. No I/O, key discovery, logging, or plaintext fallback.

This module is optional: install the relay dependency lock explicitly. Production
callers must load trusted Pairing records locally, never from an envelope.
"""
from dataclasses import dataclass, field
import base64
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
