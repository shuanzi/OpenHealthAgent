"""Real Swift CryptoKit <-> Python interoperability with public/synthetic fixtures."""
import json
from pathlib import Path
import subprocess
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519
from health_server.relay_crypto import b64,unb64,suite,canonical,seal_batch,open_envelope,sign_receipt,verify_receipt
from test_rm1_crypto import setup_keys

ROOT=Path(__file__).resolve().parents[2]


def probe(body):
    # Resolve a test-only build location; no secret-bearing argv or environment variables.
    import os
    executable=os.environ.get('RM1_SWIFT_PROBE')
    assert executable,'RM1_SWIFT_PROBE must name the compiled synthetic-only executable'
    result=subprocess.run([executable,'--synthetic-probe'],input=json.dumps(body|{'synthetic':True}).encode(),
                          capture_output=True,timeout=20)
    assert result.returncode==0,'Swift synthetic probe rejected (payload withheld)'
    return json.loads(result.stdout)


def params(p):
    names=('warehouse_id','device_id','pairing_epoch','recipient_key_id','device_signing_key_id','receipt_key_id')
    return {'identifiers':{k:getattr(p,k) for k in names},'recipient_public':b64(p.recipient_public),
            'device_public':b64(p.device_public),'receipt_public':b64(p.receipt_public)}


def test_swift_python_envelope_and_receipt_both_directions():
    p,d,k,r,b=setup_keys()
    config=params(p)
    swift=unb64(probe(config|{'action':'seal','batch':b,'device_private':b64(d.private_bytes_raw())})['envelope'])
    assert open_envelope(swift,p,k)['batch']==b
    py=seal_batch(b,p,d)
    opened=probe(config|{'action':'open','envelope':b64(py),'recipient_private':b64(k.private_bytes_raw())})
    assert json.loads(unb64(opened['plaintext']))['batch']==b
    commit=str(uuid.uuid4())
    py_receipt=sign_receipt(swift,p,r,commit)
    assert probe(config|{'action':'verify-receipt','envelope':b64(swift),'receipt':b64(py_receipt)})['verified']
    swift_receipt=unb64(probe(config|{'action':'receipt','envelope':b64(swift),
        'receipt_private':b64(r.private_bytes_raw()),'commit_id':commit})['receipt'])
    assert {k:v for k,v in json.loads(swift_receipt).items() if k!='signature'} == {k:v for k,v in json.loads(py_receipt).items() if k!='signature'}
    verify_receipt(swift_receipt,swift,p)


def test_jcs_both_implementations_use_ecmascript_numbers_and_utf16():
    for value in [{'\ue000':2,'😀':1,'a':1e-7,'b':1e20,'c':-0.0,'d':'\n/é'},
                  {'nested':[{'\r':'\u000f','€':333333333.3333333,'x':1e30,'z':0.002}]},
                  {'different':['é','e\u0301'],'empty':[],'false':False,'null':None}]:
        actual=unb64(probe({'action':'canonical','raw':b64(json.dumps(value,ensure_ascii=False).encode())})['canonical'])
        assert actual==canonical(value)


def test_rfc9180_vector_python_encrypt_swift_and_python_decrypt():
    data=json.loads((ROOT/'fixtures/relay_rm1_vectors.json').read_text())['hpke']
    case=data['encryptions'][0]
    ctx=suite()
    enc,sender=ctx.create_sender_context(ctx.kem.deserialize_public_key(bytes.fromhex(data['pkRm'])),
        info=bytes.fromhex(data['info']),eks=ctx.kem.derive_key_pair(bytes.fromhex(data['ikmE'])))
    assert enc.hex()==data['enc']
    assert sender.seal(bytes.fromhex(case['pt']),bytes.fromhex(case['aad'])).hex()==case['ct']
    recipient=ctx.create_recipient_context(enc,ctx.kem.deserialize_private_key(bytes.fromhex(data['skRm'])),info=bytes.fromhex(data['info']))
    assert recipient.open(bytes.fromhex(case['ct']),bytes.fromhex(case['aad'])).hex()==case['pt']
    opened=probe({'action':'hpke-vector',**{name:b64(bytes.fromhex(value)) for name,value in
        {'private':data['skRm'],'info':data['info'],'enc':data['enc'],'ciphertext':case['ct'],'aad':case['aad']}.items()}})
    assert unb64(opened['plaintext']).hex()==case['pt']


def test_rfc8032_signature_vector():
    v=json.loads((ROOT/'fixtures/relay_rm1_vectors.json').read_text())['ed25519']
    key=ed25519.Ed25519PrivateKey.from_private_bytes(bytes.fromhex(v['seed']))
    assert key.public_key().public_bytes_raw().hex()==v['public']
    assert key.sign(bytes.fromhex(v['message'])).hex()==v['signature']
    assert v['message']==''
    assert probe({'action':'ed25519-vector','public':b64(bytes.fromhex(v['public'])),
                  'signature':b64(bytes.fromhex(v['signature']))})['verified']


def test_swift_rejects_python_tampering_and_revocation():
    import os
    p,d,k,r,b=setup_keys()
    env=seal_batch(b,p,d)
    config=params(p)|{'action':'open','recipient_private':b64(k.private_bytes_raw())}
    cases=[]
    for field in ['enc','ciphertext','signature']:
        changed=json.loads(env)
        changed[field]=('B' if changed[field][0]=='A' else 'A')+changed[field][1:]
        cases.append(config|{'envelope':b64(canonical(changed))})
    for field in ['protocol','suite','warehouse_id','device_id','batch_id','pairing_epoch','envelope_id','recipient_key_id','device_signing_key_id']:
        changed=json.loads(env);changed['header'][field]=str(uuid.uuid4())
        cases.append(config|{'envelope':b64(canonical(changed))})
    cases.append(config|{'envelope':b64(env),'revoked':True})
    for body in cases:
        result=subprocess.run([os.environ['RM1_SWIFT_PROBE'],'--synthetic-probe'],
            input=json.dumps(body|{'synthetic':True}).encode(),capture_output=True,timeout=20)
        assert result.returncode==1 and not result.stdout
        assert result.stderr==b'synthetic probe rejected\n'


def test_swift_rejects_large_native_integer_without_rounding():
    import os
    p,d,k,r,b=setup_keys()
    b['samples']=[{'metadata':{'n':9007199254740993}}]
    result=subprocess.run([os.environ['RM1_SWIFT_PROBE'],'--synthetic-probe'],
        input=json.dumps(params(p)|{'synthetic':True,'action':'seal','batch':b,
                                    'device_private':b64(d.private_bytes_raw())}).encode(),
        capture_output=True,timeout=20)
    assert result.returncode==1 and not result.stdout


def test_forged_receipt_with_identity_public_key_is_rejected_on_both_sides():
    from dataclasses import replace
    import os
    import pytest
    from health_server.relay_crypto import ProtocolError
    p,d,k,r,b=setup_keys()
    env=seal_batch(b,p,d)
    receipt=json.loads(sign_receipt(env,p,r,str(uuid.uuid4())))
    # R=basepoint, S=1: underlying verifiers accept this with an identity public key.
    receipt['signature']=b64(bytes.fromhex('58'+'66'*31+'01'+'00'*31))
    weak=replace(p,receipt_public=bytes.fromhex('01'+'00'*31))
    forged=canonical(receipt)
    with pytest.raises(ProtocolError): verify_receipt(forged,env,weak)
    result=subprocess.run([os.environ['RM1_SWIFT_PROBE'],'--synthetic-probe'],
        input=json.dumps(params(weak)|{'synthetic':True,'action':'verify-receipt',
                                     'envelope':b64(env),'receipt':b64(forged)}).encode(),
        capture_output=True,timeout=20)
    assert result.returncode==1 and not result.stdout


def test_swift_opens_canonical_binary64_and_distinct_unicode_metadata_keys():
    p,d,k,r,b=setup_keys()
    b['samples']=[{'metadata':{'é':1,'e\u0301':2,'n':1.0000000000000002e-6,
                             'large':1e20,'edge':float(2**53),'tiny':1.2345678912345679e-7,
                             'min':5e-324,'max':1.7976931348623157e308}}]
    env=seal_batch(b,p,d)
    opened=probe(params(p)|{'action':'open','envelope':b64(env),'recipient_private':b64(k.private_bytes_raw())})
    assert json.loads(unb64(opened['plaintext']))['batch']==b
