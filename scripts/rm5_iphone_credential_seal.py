"""Seal one synthetic upload key to the native USB acceptance session."""

import re

from health_server.relay_crypto import MAX_SAFE_INTEGER, ProtocolError, b64, canonical, suite, unb64, valid_uuid

PROTOCOL = 'oha-rm5-usb-credential-v1'
HPKE_DOMAIN = b'OHA-RM5-USB-CREDENTIAL-HPKE-v1\n'
HEADER_FIELDS = {'protocol', 'session', 'build_id', 'enrollment_sha256', 'expires_at'}


def seal_credential(header: dict, recipient_public: str, credential: bytes) -> bytes:
    """Use a fresh HPKE sender for one 32-byte credential; never perform I/O."""
    if (not isinstance(header, dict) or set(header) != HEADER_FIELDS or header['protocol'] != PROTOCOL
            or type(header['expires_at']) is not int or not 0 < header['expires_at'] <= MAX_SAFE_INTEGER
            or not isinstance(header['enrollment_sha256'], str)
            or re.fullmatch('[0-9a-f]{64}', header['enrollment_sha256']) is None):
        raise ProtocolError('invalid native credential handoff header')
    valid_uuid(header['session'])
    valid_uuid(header['build_id'])
    if not isinstance(credential, bytes) or len(credential) != 32:
        raise ProtocolError('invalid native credential length')
    raw_public = unb64(recipient_public, 32)
    aad = canonical(header)
    hpke = suite()
    try:
        encapsulated, sender = hpke.create_sender_context(
            hpke.kem.deserialize_public_key(raw_public), info=HPKE_DOMAIN + aad,
        )
        ciphertext = sender.seal(credential, aad)
    except Exception:
        raise ProtocolError('native credential handoff encryption failed') from None
    return canonical({'header': header, 'enc': b64(encapsulated), 'ciphertext': b64(ciphertext)})
