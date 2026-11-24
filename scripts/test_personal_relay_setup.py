"""个人配置 CLI 的完整本地生命周期；明确注入内存密钥，不访问 Keychain。"""
import json
import os
from pathlib import Path
import select
import time
from types import SimpleNamespace
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
import pytest

import personal_relay_setup as setup
from health_server.mac_config import MacConfig
from health_server.relay_config import RelayConfig
from health_server.relay_crypto import b64, canonical, unb64


def uid():
    return str(uuid.uuid4())


def persist_pending(path, pending):
    pending['pending_sha256'] = setup.pending_digest(pending)
    path.write_bytes(canonical(pending))


def ledger_state_path(owner_path):
    owner = setup.read_json(owner_path, private=True)
    return setup.ledger_directory(owner) / setup.ledger_state_name(owner['pairings'][0])


class MemoryKeys:
    def __init__(self):
        self.values = {}
        self.calls = []

    def factory(self, helper, warehouse, *, scope):
        assert scope == 'personal'
        self.calls.append((helper, warehouse, scope))
        return self

    def create(self, purpose, key_id):
        assert (purpose, key_id) not in self.values
        self.values[purpose, key_id] = os.urandom(32)

    def delete(self, purpose, key_id):
        self.values.pop((purpose, key_id), None)

    def load(self, purpose, key_id):
        return self.values[purpose, key_id]

    def public(self, purpose, key_id):
        key = self.load(purpose, key_id)
        kind = x25519.X25519PrivateKey if purpose == 'recipient' else ed25519.Ed25519PrivateKey
        return kind.from_private_bytes(key).public_key().public_bytes_raw()

    def sign_result(self, key_id, payload):
        return ed25519.Ed25519PrivateKey.from_private_bytes(self.load('result_signing', key_id)).sign(payload)


@pytest.fixture
def prepared(tmp_path):
    keys = MemoryKeys()
    args = SimpleNamespace(origin='https://personal-relay.example', root=tmp_path/'warehouse',
                           helper=tmp_path/'Owner.app/Contents/MacOS/MacKeychainBridge', port=18787,
                           output=tmp_path/'pending.json', warehouse_id=None, epoch=None, allow_loopback_http=False)
    reply = setup.prepare_offer(args, keys_factory=keys.factory)
    pending = setup.read_json(args.output, private=True)
    offer = pending['offer']
    device, result = ed25519.Ed25519PrivateKey.generate(), x25519.X25519PrivateKey.generate()
    enrollment = dict(protocol='oha-relay-device-enrollment-v2', warehouse_id=offer['warehouse_id'],
                      pairing_epoch=offer['pairing_epoch'], device_id=uid(), device_signing_key_id=uid(),
                      device_public=b64(device.public_key().public_bytes_raw()), upload_principal_id=uid(),
                      upload_key_id=uid(), result_recipient_key_id=uid(),
                      result_recipient_public=b64(result.public_key().public_bytes_raw()))
    path = tmp_path/'enrollment.json'
    path.write_bytes(canonical(enrollment))
    final = SimpleNamespace(pending=args.output, enrollment=path, volume_id=uid(), output_dir=tmp_path/'output')
    return keys, args, reply, pending, enrollment, final, device, result


def test_full_lifecycle_keeps_owner_nonsecret_and_rejects_reused_rotation(prepared):
    keys, args, reply, pending, enrollment, final, _, _ = prepared
    assert len(keys.values) == 6 and pending['ready'] is True
    assert reply['offer_sha256'] == setup.digest(pending['offer'])
    assert args.output.stat().st_mode & 0o777 == 0o600
    setup.finalize_pairing(final, keys_factory=keys.factory)
    owner_file = final.output_dir/'owner.json'
    owner_raw = owner_file.read_bytes(); owner = json.loads(owner_raw)
    cfg = MacConfig.from_mapping(owner)
    relay = json.loads((final.output_dir/'relay-config.json').read_bytes())
    relay_cfg = RelayConfig.from_mapping(relay, Path('/data/queue'))
    assert cfg.synthetic_only is relay_cfg.synthetic_only is False
    assert cfg.results_enabled and relay_cfg.results_enabled
    upload = unb64((final.output_dir/'upload-key.b64').read_text().strip(), 32)
    assert upload != keys.load('consumer', cfg.key_ids['consumer'])
    for secret in keys.values.values():
        assert b64(secret).encode() not in owner_raw and secret.hex().encode() not in owner_raw
    assert final.output_dir.stat().st_mode & 0o777 == 0o700
    for path in final.output_dir.iterdir():
        assert path.stat().st_mode & 0o777 == 0o600
    # Canonical offer passes the existing v2 phone handoff validator.
    from rm5_iphone_core import validate_offer
    validate_offer(canonical(pending['offer']).decode(), 'physical-results', expected_origin=args.origin)
    renewed = enrollment | {'upload_principal_id': uid(), 'upload_key_id': uid()}
    final.enrollment.write_bytes(canonical(renewed))
    rotate = SimpleNamespace(owner_config=owner_file, enrollment=final.enrollment,
                             volume_id=final.volume_id, output_dir=final.output_dir.parent/'rotation')
    setup.rotate_upload_key(rotate, keys_factory=keys.factory)
    rotated = json.loads((rotate.output_dir/'relay-config.json').read_bytes())
    assert owner_file.read_bytes() == owner_raw and rotated['pairings'] == relay['pairings']
    assert rotated['credentials'][1] == relay['credentials'][1]
    assert rotated['credentials'][0]['secret'] != relay['credentials'][0]['secret']
    assert rotated['credentials'][0]['key_id'] == renewed['upload_key_id']
    assert set(p.name for p in rotate.output_dir.iterdir()) == {'relay-config.json', 'upload-key.b64'}
    # Compare against the latest issued IDs, including a subsequent rotation.
    rotate.output_dir = rotate.output_dir.parent/'reuse'
    with pytest.raises(setup.SetupError):
        setup.rotate_upload_key(rotate, keys_factory=keys.factory)
    renewed.update(upload_principal_id=uid(), upload_key_id=uid())
    final.enrollment.write_bytes(canonical(renewed))
    setup.rotate_upload_key(rotate, keys_factory=keys.factory)


@pytest.mark.parametrize('field,value', [
    ('protocol', 'oha-relay-device-enrollment-v1'), ('warehouse_id', uid()), ('pairing_epoch', uid()),
    ('device_id', 'invalid'), ('device_signing_key_id', 'bad'), ('upload_principal_id', 'bad'),
    ('upload_key_id', 'bad'), ('result_recipient_key_id', 'bad'),
    ('device_public', 'AAAA'), ('result_recipient_public', 'AAAA'),
    ('device_public', b64(bytes(32))), ('result_recipient_public', b64(bytes(31))),
])
def test_enrollment_negative_fields_fail_before_output(prepared, field, value):
    keys, _, _, _, enrollment, final, _, _ = prepared
    enrollment[field] = value
    final.enrollment.write_bytes(canonical(enrollment))
    with pytest.raises((ValueError, TypeError)):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    assert not final.output_dir.exists()


@pytest.mark.parametrize('tamper', ['extra', 'missing', 'public_collision', 'key_id_collision', 'principal_collision',
                                   'device_matches_recipient', 'bad_pending_hash', 'bad_pending_origin',
                                   'bad_pending_path', 'native_public_mismatch', 'bad_volume'])
def test_enrollment_and_pending_binding_guards(prepared, tamper):
    keys, args, _, pending, enrollment, final, _, _ = prepared
    if tamper == 'extra':
        enrollment['unexpected'] = True
    elif tamper == 'missing':
        enrollment.pop('device_public')
    elif tamper == 'public_collision':
        enrollment['result_recipient_public'] = enrollment['device_public']
    elif tamper == 'key_id_collision':
        enrollment['upload_key_id'] = pending['owner']['key_ids']['worker']
    elif tamper == 'principal_collision':
        enrollment['upload_principal_id'] = pending['owner']['consumer_principal_id']
    elif tamper == 'device_matches_recipient':
        enrollment['device_public'] = pending['offer']['recipient_public']
    elif tamper == 'bad_pending_hash':
        pending['offer_sha256'] = '0'*64
    elif tamper == 'bad_pending_origin':
        pending['offer']['origin'] = 'http://127.0.0.1:8080'
        pending['owner']['relay_origin'] = pending['offer']['origin']
        pending['offer_sha256'] = setup.digest(pending['offer'])
    elif tamper == 'bad_pending_path':
        pending['owner']['root'] = '/unsafe/Containers/data'
    elif tamper == 'native_public_mismatch':
        keys.values['receipt', pending['owner']['key_ids']['receipt']] = os.urandom(32)
    else:
        final.volume_id = 'bad'
    persist_pending(args.output,pending)
    final.enrollment.write_bytes(canonical(enrollment))
    with pytest.raises((ValueError, TypeError)):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    assert not final.output_dir.exists()


@pytest.mark.parametrize('field', ['warehouse_id', 'pairing_epoch', 'device_id', 'device_signing_key_id',
                                   'device_public', 'result_recipient_key_id', 'result_recipient_public',
                                   'upload_principal_id', 'upload_key_id'])
def test_rotation_requires_same_pairing_and_both_new_upload_ids(prepared, field):
    keys, _, _, _, enrollment, final, _, _ = prepared
    setup.finalize_pairing(final, keys_factory=keys.factory)
    renewed = enrollment | {'upload_principal_id': uid(), 'upload_key_id': uid()}
    if field.startswith('upload_'):
        renewed[field] = enrollment[field]
    elif field.endswith('_public'):
        renewed[field] = b64(os.urandom(32))
    else:
        renewed[field] = uid()
    final.enrollment.write_bytes(canonical(renewed))
    rotate = SimpleNamespace(owner_config=final.output_dir/'owner.json', enrollment=final.enrollment,
                             volume_id=final.volume_id, output_dir=final.output_dir.parent/'rotation')
    before = (final.output_dir/setup.STATE_NAME).read_bytes()
    with pytest.raises(ValueError):
        setup.rotate_upload_key(rotate, keys_factory=keys.factory)
    assert (final.output_dir/setup.STATE_NAME).read_bytes() == before
    assert not rotate.output_dir.exists()


@pytest.mark.parametrize('origin,allowed', [('http://personal.example', False), ('http://127.0.0.1:8080', False),
    ('http://127.0.0.1:8080', True), ('http://127.0.0.2:8080', True), ('https://user@example.com', False),
    ('https://example.com/path', False)])
def test_prepare_origin_gate_before_key_allocation(prepared, origin, allowed):
    keys, args, _, _, _, _, _, _ = prepared
    args.output = args.output.parent/'new.json'; args.origin = origin; args.allow_loopback_http = allowed
    count = len(keys.values)
    if origin == 'http://127.0.0.1:8080' and allowed:
        setup.prepare_offer(args, keys_factory=keys.factory)
        assert len(keys.values) == count + 6
    else:
        with pytest.raises(ValueError):
            setup.prepare_offer(args, keys_factory=keys.factory)
        assert len(keys.values) == count and not args.output.exists()


def test_prepare_cleanup_and_no_overwrite(prepared):
    keys, args, _, _, _, _, _, _ = prepared
    count = len(keys.values)
    with pytest.raises(FileExistsError):
        setup.prepare_offer(args, keys_factory=keys.factory)
    assert len(keys.values) == count
    args.output = args.output.parent/'failure.json'
    original = keys.create
    def failed(purpose, key_id):
        original(purpose, key_id)
        if purpose == 'receipt':
            raise OSError('injected create reply loss')
    keys.create = failed
    with pytest.raises(OSError):
        setup.prepare_offer(args, keys_factory=keys.factory)
    assert len(keys.values) == count and not args.output.exists()


@pytest.mark.parametrize('issue', ['permissions', 'symlink', 'duplicate_json', 'output_not_private', 'existing_output', 'equal_hmac'])
def test_files_and_secret_separation_fail_closed(prepared, issue, monkeypatch):
    keys, args, _, _, _, final, _, _ = prepared
    if issue == 'permissions':
        args.output.chmod(0o644)
    elif issue == 'symlink':
        link = args.output.parent/'link.json'; link.symlink_to(args.output); final.pending = link
    elif issue == 'duplicate_json':
        final.enrollment.write_bytes(b'{"protocol":"x","protocol":"y"}')
    elif issue in ('output_not_private', 'existing_output'):
        final.output_dir.mkdir(mode=0o755 if issue == 'output_not_private' else 0o700)
        if issue == 'existing_output':
            (final.output_dir/'owner.json').write_text('preserve')
    else:
        monkeypatch.setattr(setup.secrets, 'token_bytes', lambda n: keys.load('consumer', setup.read_json(args.output)['owner']['key_ids']['consumer']))
    with pytest.raises((ValueError, OSError)):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    if issue == 'existing_output':
        assert (final.output_dir/'owner.json').read_text() == 'preserve'


def test_cli_main_and_error_output_never_include_keys(prepared, capsys):
    keys, args, _, _, _, final, _, _ = prepared
    assert setup.main(['finalize-pairing', '--pending', str(args.output), '--enrollment', str(final.enrollment),
                       '--volume-id', final.volume_id, '--output-dir', str(final.output_dir)], keys_factory=keys.factory) == 0
    assert setup.main(['finalize-pairing', '--pending', str(args.output), '--enrollment', str(final.enrollment),
                       '--volume-id', final.volume_id, '--output-dir', str(final.output_dir)], keys_factory=keys.factory) == 1
    captured = capsys.readouterr()
    for secret in keys.values.values():
        assert b64(secret) not in captured.out + captured.err
    assert 'Traceback' not in captured.err


def test_cli_prepare_explicit_identity_and_rotate(prepared, capsys):
    keys, args, _, _, enrollment, final, _, _ = prepared
    output = args.output.parent/'explicit.json'
    warehouse, epoch = uid(), uid()
    assert setup.main(['prepare-offer', '--origin', args.origin, '--root', str(args.root), '--helper', str(args.helper),
                       '--port', str(args.port), '--output', str(output), '--warehouse-id', warehouse, '--epoch', epoch],
                      keys_factory=keys.factory) == 0
    pending = setup.read_json(output)
    assert pending['offer']['warehouse_id'] == warehouse and pending['offer']['pairing_epoch'] == epoch
    setup.finalize_pairing(final, keys_factory=keys.factory)
    enrollment.update(upload_principal_id=uid(), upload_key_id=uid())
    final.enrollment.write_bytes(canonical(enrollment))
    assert setup.main(['rotate-upload-key', '--owner-config', str(final.output_dir/'owner.json'),
                       '--enrollment', str(final.enrollment), '--volume-id', final.volume_id,
                       '--output-dir', str(final.output_dir.parent/'new-keys')], keys_factory=keys.factory) == 0
    captured = capsys.readouterr()
    assert not captured.err and 'upload-key-rotated' in captured.out


@pytest.mark.parametrize('field,value', [('root', 'relative'), ('helper', 'relative'), ('root', '/untrusted/Worker.app/data'),
    ('root', '/untrusted/Containers/data'), ('helper', '/untrusted/Group Containers/helper'),
    ('port', 1023), ('port', 65536), ('warehouse_id', 'bad'), ('epoch', 'bad')])
def test_prepare_rejects_invalid_metadata_without_creating_keys(prepared, field, value):
    keys, args, _, _, _, _, _, _ = prepared
    count = len(keys.values)
    args.output = args.output.parent/'rejected.json'
    setattr(args, field, value)
    with pytest.raises(ValueError):
        setup.prepare_offer(args, keys_factory=keys.factory)
    assert not args.output.exists() and len(keys.values) == count


def rotation_args(prepared):
    keys, _, _, _, enrollment, final, _, _ = prepared
    setup.finalize_pairing(final, keys_factory=keys.factory)
    renewed = enrollment | {'upload_principal_id':uid(), 'upload_key_id':uid()}
    final.enrollment.write_bytes(canonical(renewed))
    args = SimpleNamespace(owner_config=final.output_dir/'owner.json', enrollment=final.enrollment,
                           volume_id=final.volume_id, output_dir=final.output_dir.parent/'rotation')
    return args, renewed


def test_finalize_consumes_pending_once_even_for_another_output_directory(prepared, monkeypatch):
    keys, args, _, pending, _, final, _, _ = prepared
    setup.finalize_pairing(final, keys_factory=keys.factory)
    before = {p.name:p.read_bytes() for p in final.output_dir.iterdir()}
    marker = setup.ledger_directory(pending['owner'])/setup.consumption_marker(pending)
    assert marker.is_file() and marker.stat().st_mode & 0o777 == 0o600
    def forbidden(*args):
        pytest.fail('repeat finalize must not mint another secret')
    monkeypatch.setattr(setup.secrets, 'token_bytes', forbidden)
    final.output_dir = final.output_dir.parent/'duplicate'
    with pytest.raises(setup.SetupError, match='只读拒绝重复'):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    assert not final.output_dir.exists()
    original = final.output_dir.parent/'output'
    assert {p.name:p.read_bytes() for p in original.iterdir()} == before
    # Another name for the same offer in the same trusted directory is consumed too.
    copy = args.output.parent/'copy.json'; copy.write_bytes(args.output.read_bytes()); copy.chmod(0o600)
    final.pending = copy
    with pytest.raises(setup.SetupError, match='只读拒绝重复'):
        setup.finalize_pairing(final, keys_factory=keys.factory)


def test_pending_copy_in_another_private_directory_cannot_bypass_warehouse_ledger(prepared):
    from health_server.mac_store import MacWarehouse
    keys, args, _, pending, _, final, _, _ = prepared
    root=Path(pending['owner']['root']);root.mkdir(mode=0o700)
    setup.finalize_pairing(final,keys_factory=keys.factory)
    ledger=setup.ledger_directory(pending['owner'])
    assert ledger.parent==root.parent and ledger!=root and ledger.stat().st_mode & 0o777==0o700
    assert not list(root.iterdir())
    copy_dir=args.output.parent/'independent-private-copy';copy_dir.mkdir(mode=0o700)
    copy=copy_dir/'pending.json';copy.write_bytes(args.output.read_bytes());copy.chmod(0o600)
    first_owner=final.output_dir/'owner.json'
    final.pending=copy;final.output_dir=copy_dir/'new-output'
    before={p.name:p.read_bytes() for p in ledger.iterdir()}
    def forbidden(*args,**kwargs):pytest.fail('consumed offer must reject before protected key access')
    with pytest.raises(setup.SetupError,match='只读拒绝重复'):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not list(root.iterdir())
    assert {p.name:p.read_bytes() for p in ledger.iterdir()}==before
    MacWarehouse.initialize(MacConfig.read(first_owner),keys)
    assert (root/'warehouse.db').is_file()


def test_warehouse_ledger_serializes_independent_pending_copies(prepared):
    keys, _, _, pending, _, final, _, _=prepared
    ledger=setup.ledger_directory(pending['owner'])
    def forbidden(*args,**kwargs):pytest.fail('ledger lock must reject before protected key access')
    with setup.private_directory(ledger,create=True) as fd,setup.locked_setup_ledger(fd):
        with pytest.raises(BlockingIOError):
            setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists()
    setup.finalize_pairing(final,keys_factory=keys.factory)


def test_pending_owner_binding_rejects_root_changes_before_any_key_access(prepared):
    _, args, _, pending, _, final, _, _=prepared
    pending['owner']['root']=str(args.output.parent/'different-warehouse')
    persist_pending(args.output,pending)
    def forbidden(*args,**kwargs):pytest.fail('owner binding mismatch must reject before keys')
    with pytest.raises(setup.SetupError):setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not setup.ledger_directory(pending['owner']).exists()


def test_root_filesystem_cannot_be_a_warehouse_anchor(prepared):
    keys,args,*_=prepared
    args.root=Path('/');args.output=args.output.parent/'invalid-anchor.json'
    before=dict(keys.values)
    with pytest.raises(setup.SetupError):setup.prepare_offer(args,keys_factory=keys.factory)
    assert keys.values==before and not args.output.exists()


def test_rotation_keeps_full_history_and_reports_persistent_revocations(prepared):
    keys, _, _, _, first, final, _, _ = prepared
    args, second = rotation_args(prepared)
    owner_raw = args.owner_config.read_bytes()
    reply = setup.rotate_upload_key(args, keys_factory=keys.factory)
    assert reply['previous_upload_principal_id'] == first['upload_principal_id']
    assert reply['previous_upload_key_id'] == first['upload_key_id']
    third = second | {'upload_principal_id':uid(), 'upload_key_id':uid()}
    args.enrollment.write_bytes(canonical(third)); args.output_dir = args.output_dir.parent/'third'
    reply = setup.rotate_upload_key(args, keys_factory=keys.factory)
    assert reply['previous_upload_principal_id'] == second['upload_principal_id']
    assert reply['previous_upload_key_id'] == second['upload_key_id']
    state_path = args.owner_config.parent/setup.STATE_NAME
    state = setup.read_json(state_path, private=True)
    assert state['used_upload_principal_ids'] == [p['upload_principal_id'] for p in (first,second,third)]
    assert state['used_upload_key_ids'] == [p['upload_key_id'] for p in (first,second,third)]
    assert state['revoked_upload_key_ids'] == [p['upload_key_id'] for p in (first,second)]
    assert state['active_upload_key_id'] == third['upload_key_id']
    before = state_path.read_bytes()
    for older in (first, second):
        for field in ('upload_principal_id','upload_key_id'):
            attempted = third | {'upload_principal_id':uid(), 'upload_key_id':uid(), field:older[field]}
            args.enrollment.write_bytes(canonical(attempted)); args.output_dir = args.output_dir.parent/uid()
            with pytest.raises(setup.SetupError):
                setup.rotate_upload_key(args, keys_factory=keys.factory)
            assert not args.output_dir.exists() and state_path.read_bytes() == before
    assert args.owner_config.read_bytes() == owner_raw


LOW_ORDER_X25519 = [
    bytes(32), (1).to_bytes(32,'little'),
    bytes.fromhex('e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800'),
    bytes.fromhex('5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157'),
    *[value.to_bytes(32,'little') for value in (2**255-20, 2**255-19, 2**255-18)],
]
LOW_ORDER_X25519 += [raw[:-1]+bytes([raw[-1] | 0x80]) for raw in LOW_ORDER_X25519]


@pytest.mark.parametrize('raw', LOW_ORDER_X25519, ids=lambda raw:raw.hex()[:10]+'-'+str(raw[-1]))
@pytest.mark.parametrize('field', ['recipient_public','result_recipient_public'])
def test_low_order_x25519_keys_rejected_before_any_output(prepared, field, raw):
    keys, args, _, pending, enrollment, final, _, _ = prepared
    if field == 'recipient_public':
        pending['offer'][field] = b64(raw)
        pending['offer_sha256'] = setup.digest(pending['offer'])
        persist_pending(args.output,pending)
    else:
        enrollment[field] = b64(raw)
        final.enrollment.write_bytes(canonical(enrollment))
    with pytest.raises(ValueError):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    assert not final.output_dir.exists()


@pytest.mark.parametrize('field', ['device_public','receipt_public','result_signing_public'])
@pytest.mark.parametrize('raw', [bytes(32), (2**255-19).to_bytes(32,'little')])
def test_small_order_or_noncanonical_ed25519_rejected(prepared, field, raw):
    keys, args, _, pending, enrollment, final, _, _ = prepared
    if field == 'device_public':
        enrollment[field] = b64(raw)
        final.enrollment.write_bytes(canonical(enrollment))
    else:
        pending['offer'][field] = b64(raw)
        pending['offer_sha256'] = setup.digest(pending['offer'])
        persist_pending(args.output,pending)
    with pytest.raises(ValueError):
        setup.finalize_pairing(final, keys_factory=keys.factory)
    assert not final.output_dir.exists()


@pytest.mark.parametrize('stage', ['write','file_fsync','replace'])
@pytest.mark.parametrize('target', ['ledger','owner'])
def test_state_update_failure_preserves_old_bytes_and_cleans_temporary_files(prepared, monkeypatch, stage, target):
    keys, *_ = prepared
    args, _ = rotation_args(prepared)
    state_path = args.owner_config.parent/setup.STATE_NAME
    before = state_path.read_bytes()
    authority = ledger_state_path(args.owner_config)
    target_name = authority.name if target=='ledger' else setup.STATE_NAME
    def forbidden(*args):pytest.fail('state must commit before minting any HMAC')
    monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    temp_fds = set()
    real_open, real_fdopen, real_fsync, real_replace = os.open, os.fdopen, os.fsync, os.replace

    def tracked_open(path, flags, *a, **kw):
        fd = real_open(path,flags,*a,**kw)
        if str(path).startswith('.'+target_name+'.'):
            assert kw.get('dir_fd') is not None
            temp_fds.add(fd)
        else:
            temp_fds.discard(fd)
        return fd

    class WriteFailure:
        def __init__(self, stream):self.stream=stream
        def __enter__(self):return self
        def __exit__(self,*args):self.stream.close()
        def fileno(self):return self.stream.fileno()
        def write(self, data):
            self.stream.write(data[:10])
            raise OSError('injected partial state write')

    def fdopen(fd,*a,**kw):
        stream = real_fdopen(fd,*a,**kw)
        return WriteFailure(stream) if stage=='write' and fd in temp_fds else stream

    def fsync(fd):
        if stage=='file_fsync' and fd in temp_fds:
            raise OSError('injected state file fsync failure')
        return real_fsync(fd)

    def replace(src,dst,**kw):
        if dst == target_name:
            assert kw.get('src_dir_fd') == kw.get('dst_dir_fd') is not None
            if stage=='replace':raise OSError('injected atomic replace failure')
        return real_replace(src,dst,**kw)

    monkeypatch.setattr(setup.os,'open',tracked_open)
    monkeypatch.setattr(setup.os,'fdopen',fdopen)
    monkeypatch.setattr(setup.os,'fsync',fsync)
    monkeypatch.setattr(setup.os,'replace',replace)
    with pytest.raises(OSError if target=='ledger' else setup.StateCommitUncertain):
        setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert state_path.read_bytes() == before
    assert not list(state_path.parent.glob('.'+setup.STATE_NAME+'.*'))
    assert not list(authority.parent.glob('.'+authority.name+'.*'))
    assert not list(args.output_dir.iterdir())
    if target=='ledger':
        assert authority.read_bytes()==before
        for name in setup.upload_markers(setup.read_json(args.enrollment)):
            assert not (authority.parent/name).exists()
    else:
        assert authority.read_bytes()!=before
        issued=setup.read_json(args.enrollment)
        assert setup.read_json(authority)['active_upload_key_id']==issued['upload_key_id']
        for name in setup.upload_markers(issued):assert (authority.parent/name).is_file()


def test_post_replace_directory_sync_failure_consumes_ids_without_generating_hmac(prepared,monkeypatch):
    keys, *_ = prepared
    args, renewed = rotation_args(prepared)
    real_replace, real_fsync = os.replace, os.fsync
    replaced = [False]
    def replace(src,dst,**kw):
        result=real_replace(src,dst,**kw)
        if dst==setup.STATE_NAME:replaced[0]=True
        return result
    def fsync(fd):
        if replaced[0]:
            replaced[0]=False
            raise OSError('injected directory sync failure after replace')
        return real_fsync(fd)
    monkeypatch.setattr(setup.os,'replace',replace)
    monkeypatch.setattr(setup.os,'fsync',fsync)
    def forbidden(*args):pytest.fail('uncertain state commit must precede any HMAC generation')
    monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    with pytest.raises(setup.StateCommitUncertain):
        setup.rotate_upload_key(args,keys_factory=keys.factory)
    state=setup.read_json(args.owner_config.parent/setup.STATE_NAME)
    assert state['active_upload_key_id'] == renewed['upload_key_id']
    assert not list(args.output_dir.iterdir())
    assert not list(args.owner_config.parent.glob('.'+setup.STATE_NAME+'.*'))
    args.output_dir=args.output_dir.parent/'retry-uncertain-commit'
    with pytest.raises(setup.SetupError):setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert not args.output_dir.exists()


@pytest.mark.parametrize('target', ['output','owner'])
@pytest.mark.parametrize('symlink', [False,True])
def test_replaced_directory_never_redirects_secret_files_or_state(prepared,monkeypatch,target,symlink):
    keys, *_ = prepared
    args, _ = rotation_args(prepared)
    before=(args.owner_config.parent/setup.STATE_NAME).read_bytes()
    victim=args.output_dir if target=='output' else args.owner_config.parent
    moved=victim.with_name(victim.name+'-moved')
    attacker=victim.with_name(victim.name+'-attacker');attacker.mkdir(mode=0o700)
    real_open=os.open
    swapped=[False]
    def open_and_swap(path,flags,*a,**kw):
        fd=real_open(path,flags,*a,**kw)
        if Path(path)==victim and flags & os.O_DIRECTORY and not swapped[0]:
            swapped[0]=True
            victim.rename(moved)
            if symlink:victim.symlink_to(attacker,target_is_directory=True)
            else:victim.mkdir(mode=0o700)
        if str(path) in ('owner.json',setup.STATE_NAME,'relay-config.json','upload-key.b64'):
            assert kw.get('dir_fd') is not None
            if flags & os.O_CREAT:
                assert flags & os.O_EXCL and flags & os.O_NOFOLLOW
        return fd
    monkeypatch.setattr(setup.os,'open',open_and_swap)
    with pytest.raises((ValueError,OSError)):
        setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert swapped[0] and not list(attacker.iterdir())
    actual_owner=moved if target=='owner' else args.owner_config.parent
    assert (actual_owner/setup.STATE_NAME).read_bytes()==before
    assert not list((moved if target=='output' else args.output_dir).iterdir())


def test_owner_directory_symlink_rejected_before_loading_any_key(prepared,monkeypatch):
    keys, *_ = prepared
    args, _ = rotation_args(prepared)
    alias=args.owner_config.parent.with_name('owner-alias');alias.symlink_to(args.owner_config.parent,target_is_directory=True)
    args.owner_config=alias/'owner.json'
    def forbidden(*args,**kw):pytest.fail('symlink must reject before Keychain access')
    with pytest.raises(OSError):
        setup.rotate_upload_key(args,keys_factory=forbidden)


@pytest.mark.parametrize('target', ['owner','output'])
@pytest.mark.parametrize('invalid', ['permissions','uid'])
def test_sensitive_directory_identity_and_permissions_fail_closed(prepared,monkeypatch,target,invalid):
    import stat
    keys, *_ = prepared
    args, _ = rotation_args(prepared)
    victim=args.owner_config.parent if target=='owner' else args.output_dir
    if target=='output':victim.mkdir(mode=0o700)
    if invalid=='permissions':
        victim.chmod(0o711)
    else:
        identity=victim.stat()
        real=os.fstat
        def fstat(fd):
            info=real(fd)
            if stat.S_ISDIR(info.st_mode) and (info.st_dev,info.st_ino)==(identity.st_dev,identity.st_ino):
                return SimpleNamespace(st_mode=info.st_mode,st_uid=os.getuid()+1,st_dev=info.st_dev,st_ino=info.st_ino)
            return info
        monkeypatch.setattr(setup.os,'fstat',fstat)
    def forbidden(*args):pytest.fail('unsafe directory must reject before minting upload HMAC')
    monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    with pytest.raises(setup.SetupError):
        setup.rotate_upload_key(args,keys_factory=keys.factory)
    if args.output_dir.exists():
        assert not list(args.output_dir.iterdir())


@pytest.mark.parametrize('operation', ['prepare','rotate'])
@pytest.mark.parametrize('interruption', ['directory_fsync','replace_return','helper_return'])
def test_post_replace_interrupt_preserves_ready_keys_or_consumed_ids(prepared,monkeypatch,operation,interruption):
    keys,args,*_=prepared
    if operation=='rotate':
        action,renewed=rotation_args(prepared)
        name=setup.STATE_NAME
        def forbidden(*args):pytest.fail('interrupted write-ahead state must not mint any HMAC')
        monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    else:
        args.output=args.output.parent/'interrupt-pending.json'
        action=args;name=args.output.name
        before=len(keys.values)
    real_replace,real_fsync,real_helper=os.replace,os.fsync,setup.replace_private
    replaced=[False]
    def replace(src,dst,**kw):
        result=real_replace(src,dst,**kw)
        if dst==name:
            replaced[0]=True
            if interruption=='replace_return':raise KeyboardInterrupt()
        return result
    def fsync(fd):
        if replaced[0] and interruption=='directory_fsync':
            replaced[0]=False
            raise KeyboardInterrupt()
        return real_fsync(fd)
    def helper(fd,target,value):
        real_helper(fd,target,value)
        if target==name and interruption=='helper_return':raise KeyboardInterrupt()
    monkeypatch.setattr(setup.os,'replace',replace)
    monkeypatch.setattr(setup.os,'fsync',fsync)
    monkeypatch.setattr(setup,'replace_private',helper)
    with pytest.raises(setup.StateCommitUncertain):
        if operation=='rotate':setup.rotate_upload_key(action,keys_factory=keys.factory)
        else:setup.prepare_offer(action,keys_factory=keys.factory)
    if operation=='rotate':
        state=setup.read_json(action.owner_config.parent/setup.STATE_NAME)
        assert state['active_upload_key_id']==renewed['upload_key_id']
        assert not list(action.output_dir.iterdir())
        assert not list(action.owner_config.parent.glob('.'+setup.STATE_NAME+'.*'))
        action.output_dir=action.output_dir.parent/'retry-interrupted-state'
        with pytest.raises(setup.SetupError):setup.rotate_upload_key(action,keys_factory=keys.factory)
        assert not action.output_dir.exists()
    else:
        pending=setup.read_json(action.output,private=True)
        assert pending['ready'] is True and len(keys.values)==before+6
        for purpose,key_id in pending['owner']['key_ids'].items():
            assert (purpose,key_id) in keys.values
        for purpose in setup.PUBLIC_PURPOSES:
            assert b64(keys.public(purpose,pending['owner']['key_ids'][purpose]))==pending['offer'][purpose+'_public']


@pytest.mark.parametrize('operation', ['prepare','rotate'])
def test_uncertain_disk_read_never_allows_destructive_rollback(prepared,monkeypatch,operation):
    keys,args,*_=prepared
    if operation=='rotate':action,_=rotation_args(prepared)
    else:
        args.output=args.output.parent/'unreadable-pending.json';action=args
        before=len(keys.values)
    failed=[False]
    real_read=setup.read_json_at
    def fail_replace(*args):
        failed[0]=True
        raise OSError('injected pre-commit failure')
    def read(*args):
        if failed[0]:raise OSError('cannot establish disk state')
        return real_read(*args)
    monkeypatch.setattr(setup,'replace_private',fail_replace)
    monkeypatch.setattr(setup,'read_json_at',read)
    with pytest.raises(setup.StateCommitUncertain):
        if operation=='rotate':setup.rotate_upload_key(action,keys_factory=keys.factory)
        else:setup.prepare_offer(action,keys_factory=keys.factory)
    if operation=='rotate':
        assert not list(action.output_dir.iterdir())
    else:
        assert len(keys.values)==before+6 and action.output.is_file()


@pytest.mark.parametrize('alias', ['recipient_high_bit','result_high_bit','result_mod_prime'])
def test_noncanonical_x25519_alias_cannot_reuse_mac_recipient_key(prepared,alias):
    _,args,_,pending,enrollment,final,_,_=prepared
    recipient=unb64(pending['offer']['recipient_public'],32)
    if alias=='recipient_high_bit':
        pending['offer']['recipient_public']=b64(recipient[:-1]+bytes([recipient[-1] ^ 0x80]))
    elif alias=='result_high_bit':
        enrollment['result_recipient_public']=b64(recipient[:-1]+bytes([recipient[-1] ^ 0x80]))
    else:
        pending['offer']['recipient_public']=b64((9).to_bytes(32,'little'))
        enrollment['result_recipient_public']=b64((2**255-19+9).to_bytes(32,'little'))
    pending['offer_sha256']=setup.digest(pending['offer'])
    persist_pending(args.output,pending);final.enrollment.write_bytes(canonical(enrollment))
    def forbidden(*args,**kwargs):pytest.fail('public-key policy must reject before protected key access')
    with pytest.raises(ValueError):setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists()


@pytest.mark.parametrize('field', ['device_public','receipt_public','result_signing_public'])
def test_off_curve_ed25519_public_keys_are_rejected(prepared,field):
    from health_server.relay_crypto import validate_signing_public
    _,args,_,pending,enrollment,final,_,_=prepared
    raw=(2).to_bytes(32,'little')
    validate_signing_public(raw)  # Canonical and not small order, but not on curve.
    if field=='device_public':
        enrollment[field]=b64(raw);final.enrollment.write_bytes(canonical(enrollment))
    else:
        pending['offer'][field]=b64(raw);pending['offer_sha256']=setup.digest(pending['offer'])
        persist_pending(args.output,pending)
    def forbidden(*args,**kwargs):pytest.fail('curve check must reject before protected key access')
    with pytest.raises(ValueError):setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists()


def test_prepare_requires_literal_false_readiness_before_key_rollback(prepared,monkeypatch):
    keys,args,*_=prepared
    args.output=args.output.parent/'numeric-readiness.json'
    before=len(keys.values)
    real_replace=setup.replace_private
    def corrupt_then_interrupt(fd,name,value):
        old=setup.read_json_at(fd,name)
        old['ready']=0
        real_replace(fd,name,old)
        raise KeyboardInterrupt()
    monkeypatch.setattr(setup,'replace_private',corrupt_then_interrupt)
    with pytest.raises(setup.StateCommitUncertain):setup.prepare_offer(args,keys_factory=keys.factory)
    assert len(keys.values)==before+6 and setup.read_json(args.output)['ready']==0


def test_prepare_resolves_ancestor_symlink_and_retarget_cannot_reissue(prepared):
    keys,args,_,pending,enrollment,final,_,_=prepared
    first=args.output.parent/'real-first';first.mkdir(mode=0o700)
    second=args.output.parent/'real-second';second.mkdir(mode=0o700)
    link=args.output.parent/'warehouse-parent';link.symlink_to(first,target_is_directory=True)
    args.root=link/'warehouse';args.output=args.output.parent/'anchored-pending.json'
    setup.prepare_offer(args,keys_factory=keys.factory)
    anchored=setup.read_json(args.output)
    assert anchored['owner']['root']==str((first/'warehouse').resolve())
    assert anchored['owner_sha256']==setup.digest(anchored['owner'])
    enrollment.update(warehouse_id=anchored['offer']['warehouse_id'],pairing_epoch=anchored['offer']['pairing_epoch'])
    final.pending=args.output;final.enrollment.write_bytes(canonical(enrollment))
    final.output_dir=args.output.parent/'anchored-output'
    setup.finalize_pairing(final,keys_factory=keys.factory)
    marker=setup.consumption_marker(anchored)
    ledger=setup.ledger_directory(anchored['owner'])
    assert (ledger/marker).read_bytes()==(args.output.parent/marker).read_bytes()
    link.unlink();link.symlink_to(second,target_is_directory=True)
    final.output_dir=args.output.parent/'after-retarget'
    def forbidden(*args,**kw):pytest.fail('retargeted ancestor must not cause another key access')
    with pytest.raises(setup.SetupError,match='只读拒绝重复'):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not list(second.iterdir())


def test_prepare_rejects_warehouse_itself_as_a_symlink(prepared):
    keys,args,*_=prepared
    target=args.output.parent/'real-warehouse';target.mkdir(mode=0o700)
    link=args.output.parent/'warehouse-link';link.symlink_to(target,target_is_directory=True)
    args.root=link;args.output=args.output.parent/'symlink-root-pending.json'
    before=dict(keys.values)
    with pytest.raises(setup.SetupError):setup.prepare_offer(args,keys_factory=keys.factory)
    assert keys.values==before and not args.output.exists() and not list(target.iterdir())


@pytest.mark.parametrize('already_symlink',[False,True])
def test_ledger_walk_refuses_symlink_in_any_ancestor_before_key_access(prepared,already_symlink):
    _,args,_,pending,_,final,_,_=prepared
    ancestor=args.output.parent/'ancestor';ancestor.mkdir(mode=0o700)
    alternate=args.output.parent/'alternate';alternate.mkdir(mode=0o700)
    pending['owner']['root']=str(ancestor.resolve()/'warehouse')
    pending['owner_sha256']=setup.digest(pending['owner'])
    persist_pending(args.output,pending)
    if already_symlink:
        # A crafted pending explicitly carrying a symlink ancestor is rejected too.
        ancestor.rmdir()
    else:
        ancestor.rename(args.output.parent/'original-ancestor')
    ancestor.symlink_to(alternate,target_is_directory=True)
    def forbidden(*args,**kw):pytest.fail('ancestor traversal must reject before Keychain access')
    with pytest.raises(OSError):setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not list(alternate.iterdir())


def test_pending_marker_survives_recreation_of_warehouse_parent(prepared):
    keys,args,_,pending,enrollment,final,_,_=prepared
    parent=args.output.parent/'rebuildable-parent';parent.mkdir(mode=0o700)
    args.root=parent/'warehouse';args.output=args.output.parent/'parent-recreation.json'
    setup.prepare_offer(args,keys_factory=keys.factory)
    pending=setup.read_json(args.output)
    enrollment.update(warehouse_id=pending['offer']['warehouse_id'],pairing_epoch=pending['offer']['pairing_epoch'])
    final.pending=args.output;final.enrollment.write_bytes(canonical(enrollment))
    setup.finalize_pairing(final,keys_factory=keys.factory)
    parent.rename(parent.with_name('old-parent'));parent.mkdir(mode=0o700)
    final.output_dir=args.output.parent/'after-parent-recreation'
    def forbidden(*args,**kw):pytest.fail('pending consumption must reject before keys')
    with pytest.raises(setup.SetupError,match='只读拒绝重复'):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not list(parent.iterdir())


def assert_consumed_retry_rejected_then_continue(args,keys,issued,first_key,monkeypatch):
    local=args.owner_config.parent/setup.STATE_NAME
    assert ledger_state_path(args.owner_config).read_bytes()==local.read_bytes()
    with monkeypatch.context() as scope:
        def forbidden(*args):pytest.fail('consumed IDs must reject before secrets.token_bytes')
        scope.setattr(setup.secrets,'token_bytes',forbidden)
        args.output_dir=args.output_dir.parent/uid()
        with pytest.raises(setup.SetupError):setup.rotate_upload_key(args,keys_factory=keys.factory)
        assert not args.output_dir.exists()
    fresh=issued | {'upload_principal_id':uid(),'upload_key_id':uid()}
    args.enrollment.write_bytes(canonical(fresh));args.output_dir=args.output_dir.parent/uid()
    reply=setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert reply['previous_upload_key_id']==issued['upload_key_id']
    assert reply['previous_upload_principal_id']==issued['upload_principal_id']
    assert reply['revoked_upload_key_ids']==[first_key,issued['upload_key_id']]
    state=setup.read_json(args.owner_config.parent/setup.STATE_NAME)
    assert state['active_upload_key_id']==fresh['upload_key_id']
    assert ledger_state_path(args.owner_config).read_bytes()==local.read_bytes()
    return reply


def test_hard_exit_after_output_fsync_cannot_issue_second_hmac_for_same_ids(prepared,monkeypatch):
    keys,_,_,_,first,_,_,_=prepared
    args,issued=rotation_args(prepared)
    original=setup.write_outputs
    child=os.fork()
    if child==0:
        try:
            def durable_then_exit(fd,outputs):
                original(fd,outputs)
                os._exit(73)  # No Python finally/rollback runs in this child.
            setup.write_outputs=durable_then_exit
            setup.rotate_upload_key(args,keys_factory=keys.factory)
        except BaseException:
            os._exit(74)
        os._exit(75)
    _,status=os.waitpid(child,0)
    assert os.WIFEXITED(status) and os.WEXITSTATUS(status)==73
    state=setup.read_json(args.owner_config.parent/setup.STATE_NAME)
    relay=setup.read_json(args.output_dir/'relay-config.json')
    assert state['active_upload_key_id']==issued['upload_key_id']==relay['credentials'][0]['key_id']
    raw_key=(args.output_dir/'upload-key.b64').read_bytes()
    assert unb64(raw_key.decode().strip(),32)==unb64(relay['credentials'][0]['secret'],32)
    original_output=args.output_dir
    assert_consumed_retry_rejected_then_continue(args,keys,issued,first['upload_key_id'],monkeypatch)
    assert (original_output/'upload-key.b64').read_bytes()==raw_key


@pytest.mark.parametrize('failure',['partial_write','output_replaced','output_interrupt','hmac_interrupt'])
def test_failure_after_id_commit_never_rolls_back_state_and_fresh_ids_recover(prepared,monkeypatch,failure):
    keys,_,_,_,first,_,_,_=prepared
    args,issued=rotation_args(prepared)
    original=setup.write_outputs
    output=args.output_dir
    moved=output.with_name('moved-output')
    attacker=output.with_name('replacement-output')
    if failure=='output_replaced':attacker.mkdir(mode=0o700)
    with monkeypatch.context() as scope:
        def fail_output(fd,outputs):
            original(fd,outputs)
            output.rename(moved);output.symlink_to(attacker,target_is_directory=True)
        if failure=='hmac_interrupt':
            def interrupted(*args):raise KeyboardInterrupt()
            scope.setattr(setup.secrets,'token_bytes',interrupted)
        elif failure=='partial_write':
            real_write_new=setup.write_new
            def partial(fd,name,raw):
                if name=='upload-key.b64':raise OSError('injected second output failure')
                return real_write_new(fd,name,raw)
            scope.setattr(setup,'write_new',partial)
        elif failure=='output_interrupt':
            real_identity=setup.require_directory_identity
            def interrupted_identity(path,fd):
                real_identity(path,fd)
                if path==output and 'upload-key.b64' in os.listdir(fd):raise KeyboardInterrupt()
            scope.setattr(setup,'require_directory_identity',interrupted_identity)
        else:
            scope.setattr(setup,'write_outputs',fail_output)
        with pytest.raises(setup.StateCommitUncertain,match='上传 ID 已消耗'):
            setup.rotate_upload_key(args,keys_factory=keys.factory)
    state=setup.read_json(args.owner_config.parent/setup.STATE_NAME)
    assert state['active_upload_key_id']==issued['upload_key_id']
    assert state['used_upload_key_ids']==[first['upload_key_id'],issued['upload_key_id']]
    assert not list((moved if failure=='output_replaced' else output).iterdir())
    if failure=='output_replaced':assert not list(attacker.iterdir())
    assert_consumed_retry_rejected_then_continue(args,keys,issued,first['upload_key_id'],monkeypatch)


def test_precommit_rotation_failure_mints_nothing_and_same_ids_can_safely_retry(prepared,monkeypatch):
    keys,*_=prepared
    args,issued=rotation_args(prepared)
    state_path=args.owner_config.parent/setup.STATE_NAME
    before=state_path.read_bytes()
    with monkeypatch.context() as scope:
        def failure(*args):raise OSError('replace failed before commit')
        def forbidden(*args):pytest.fail('HMAC must follow the durable state commit')
        scope.setattr(setup,'replace_private',failure)
        scope.setattr(setup.secrets,'token_bytes',forbidden)
        with pytest.raises(OSError):setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert state_path.read_bytes()==before and not list(args.output_dir.iterdir())
    setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert setup.read_json(state_path)['active_upload_key_id']==issued['upload_key_id']


@pytest.mark.parametrize('rebuild_ledger', [False, True])
def test_shared_parent_rebuild_cannot_reissue_backed_up_pending(prepared, rebuild_ledger):
    keys,args,_,_,enrollment,final,_,_=prepared
    shared=args.output.parent/'shared';shared.mkdir(mode=0o700)
    args.root=shared/'warehouse';args.root.mkdir(mode=0o700)
    args.output=shared/'pending.json'
    setup.prepare_offer(args,keys_factory=keys.factory)
    pending=setup.read_json(args.output,private=True)
    ledger=setup.ledger_directory(pending['owner'])
    assert pending['ledger_identity']=={'dev':ledger.stat().st_dev,'ino':ledger.stat().st_ino}
    assert pending['pending_sha256']==setup.pending_digest(pending)
    record=ledger/setup.prepared_marker(pending['offer'])
    assert setup.read_json(record)==setup.prepared_record(pending['offer_sha256'],pending['owner_sha256'],pending['ledger_identity'])
    backup=shared.parent/'backup-pending.json';backup.write_bytes(args.output.read_bytes());backup.chmod(0o600)
    enrollment.update(warehouse_id=pending['offer']['warehouse_id'],pairing_epoch=pending['offer']['pairing_epoch'])
    final.pending=args.output;final.enrollment.write_bytes(canonical(enrollment))
    setup.finalize_pairing(final,keys_factory=keys.factory)
    assert not list(args.root.iterdir())
    old=shared.with_name('shared-old');shared.rename(old);shared.mkdir(mode=0o700)
    args.output.write_bytes(backup.read_bytes());args.output.chmod(0o600)
    if rebuild_ledger:
        ledger.mkdir(mode=0o700)
        # Even copying the prepared receipt cannot recreate the anchored inode.
        copied=ledger/record.name;copied.write_bytes((old/ledger.name/record.name).read_bytes());copied.chmod(0o600)
    before={p.name for p in shared.iterdir()}
    ledger_before={p.name:p.read_bytes() for p in ledger.iterdir()} if rebuild_ledger else None
    final.output_dir=shared.parent/'repeat-after-shared-rebuild'
    def forbidden(*args,**kw):pytest.fail('recreated parent must reject before protected key access')
    with pytest.raises((setup.SetupError,FileNotFoundError)):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert {p.name for p in shared.iterdir()}==before and not final.output_dir.exists()
    if rebuild_ledger:assert {p.name:p.read_bytes() for p in ledger.iterdir()}==ledger_before
    shared.rename(shared.with_name('shared-replacement'));old.rename(shared)
    with pytest.raises(setup.SetupError,match='只读拒绝重复'):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists() and not list(args.root.iterdir())


@pytest.mark.parametrize('tamper', ['identity','pending_hash','missing_receipt','receipt_hash','receipt_identity'])
def test_prepare_ledger_binding_fails_before_keys_or_output(prepared,tamper):
    _,args,_,pending,_,final,_,_=prepared
    ledger=setup.ledger_directory(pending['owner'])
    record=ledger/setup.prepared_marker(pending['offer'])
    if tamper=='identity':
        pending['ledger_identity']['ino']+=1;persist_pending(args.output,pending)
    elif tamper=='pending_hash':
        pending['ledger_identity']['ino']+=1;args.output.write_bytes(canonical(pending))
    elif tamper=='missing_receipt':record.unlink()
    else:
        value=setup.read_json(record)
        if tamper=='receipt_hash':value['offer_sha256']='0'*64
        else:value['ledger_identity']['ino']+=1
        record.write_bytes(canonical(value))
    def forbidden(*args,**kw):pytest.fail('ledger binding must reject before protected key access')
    with pytest.raises((setup.SetupError,FileNotFoundError)):
        setup.finalize_pairing(final,keys_factory=forbidden)
    assert not final.output_dir.exists()


def test_prepare_precommit_rollback_removes_only_its_prepared_receipt(prepared,monkeypatch):
    keys,args,_,pending,*_=prepared
    ledger=setup.ledger_directory(pending['owner'])
    before={p.name:p.read_bytes() for p in ledger.iterdir()};before_keys=dict(keys.values)
    args.output=args.output.parent/'failed-ready.json'
    def failed(*args):raise OSError('injected before ready commit')
    monkeypatch.setattr(setup,'replace_private',failed)
    with pytest.raises(OSError):setup.prepare_offer(args,keys_factory=keys.factory)
    assert not args.output.exists() and keys.values==before_keys
    assert {p.name:p.read_bytes() for p in ledger.iterdir()}==before


@pytest.mark.parametrize('lock', ['state','ledger'])
def test_shared_rotation_locks_reject_owner_copy_before_reading_state(prepared,monkeypatch,lock):
    keys,_,_,pending,*_=prepared
    args,_=rotation_args(prepared)
    copy=args.owner_config.with_name('owner-copy.json')
    copy.write_bytes(args.owner_config.read_bytes());copy.chmod(0o600)
    assert copy.stat().st_ino!=args.owner_config.stat().st_ino
    args.owner_config=copy
    real_read=setup.read_json_at
    def read(fd,name):
        assert name!=setup.STATE_NAME,'shared lock must precede reading state'
        return real_read(fd,name)
    monkeypatch.setattr(setup,'read_json_at',read)
    directory=args.owner_config.parent if lock=='state' else setup.ledger_directory(pending['owner'])
    name='.pairing-state.lock' if lock=='state' else '.lock'
    def forbidden(*args,**kw):pytest.fail('lock contention must reject before Keychain or HMAC access')
    with setup.private_directory(directory) as fd,setup.locked_setup_ledger(fd,name):
        with pytest.raises(BlockingIOError):setup.rotate_upload_key(args,keys_factory=forbidden)
    assert not args.output_dir.exists()


@pytest.mark.parametrize('cross_directory', [False,True])
def test_parallel_owner_copies_mint_at_most_one_hmac(prepared,cross_directory):
    keys,*_=prepared
    args,issued=rotation_args(prepared)
    if cross_directory:
        parent=args.owner_config.parent.with_name('copied-owner');parent.mkdir(mode=0o700)
        state=parent/setup.STATE_NAME;state.write_bytes((args.owner_config.parent/setup.STATE_NAME).read_bytes());state.chmod(0o600)
    else:parent=args.owner_config.parent
    copy=parent/'owner-copy.json';copy.write_bytes(args.owner_config.read_bytes());copy.chmod(0o600)
    assert copy.stat().st_ino!=args.owner_config.stat().st_ino
    actions=[args,SimpleNamespace(**(vars(args)|{'owner_config':copy,'output_dir':args.output_dir.with_name('rotation-copy')}))]
    start_r,start_w=os.pipe();event_r,event_w=os.pipe();release_r,release_w=os.pipe()
    children=[];events=b'';statuses=[]
    real_outputs=setup.relay_outputs
    try:
        for index,action in enumerate(actions):
            child=os.fork()
            if child==0:
                try:
                    os.close(start_w);os.close(event_r);os.close(release_w)
                    os.read(start_r,1)
                    def gated(*a):
                        os.write(event_w,b'R'+str(index).encode())
                        os.read(release_r,1)  # Hold shared locks until the competitor has attempted.
                        return real_outputs(*a)
                    setup.relay_outputs=gated
                    setup.rotate_upload_key(action,keys_factory=keys.factory)
                except (setup.SetupError,BlockingIOError):
                    os.write(event_w,b'D'+str(index).encode());os._exit(42)
                except BaseException:
                    os.write(event_w,b'E'+str(index).encode());os._exit(43)
                os._exit(0)
            children.append(child)
        os.write(start_w,b'xx')
        deadline=time.monotonic()+10
        while len(events)<4:
            remaining=deadline-time.monotonic()
            if remaining<=0 or not select.select([event_r],[],[],remaining)[0]:break
            events+=os.read(event_r,4-len(events))
    finally:
        os.write(release_w,b'xx')
        for child in children:
            _,status=os.waitpid(child,0);statuses.append(os.waitstatus_to_exitcode(status))
        for fd in (start_r,start_w,event_r,event_w,release_r,release_w):os.close(fd)
    assert sorted(statuses)==[0,42] and sorted(events[::2])==sorted(b'RD')
    winners=[action for action in actions if action.output_dir.exists()]
    assert len(winners)==1
    winner=winners[0]
    state=setup.read_json(winner.owner_config.parent/setup.STATE_NAME)
    relay=setup.read_json(winner.output_dir/'relay-config.json')
    assert state['active_upload_key_id']==issued['upload_key_id']==relay['credentials'][0]['key_id']
    assert (winner.output_dir/'upload-key.b64').read_text().strip()==relay['credentials'][0]['secret']


@pytest.mark.parametrize('reuse', ['both','principal','key','initial'])
def test_copied_stale_state_cannot_reuse_any_globally_reserved_upload_id(prepared,monkeypatch,reuse):
    keys,_,_,_,first,*_=prepared
    args,issued=rotation_args(prepared)
    clone=args.owner_config.parent.with_name('stale-owner');clone.mkdir(mode=0o700)
    for name in ('owner.json',setup.STATE_NAME):
        path=clone/name;path.write_bytes((args.owner_config.parent/name).read_bytes());path.chmod(0o600)
    setup.rotate_upload_key(args,keys_factory=keys.factory)
    attempt=issued.copy()
    if reuse=='principal':attempt['upload_key_id']=uid()
    elif reuse=='key':attempt['upload_principal_id']=uid()
    elif reuse=='initial':attempt=first.copy()
    args.enrollment.write_bytes(canonical(attempt))
    args.owner_config=clone/'owner.json';args.output_dir=clone/'duplicate'
    before=(clone/setup.STATE_NAME).read_bytes()
    def forbidden(*args,**kw):pytest.fail('global ID reservation must reject before protected keys or HMAC')
    monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    with pytest.raises(setup.SetupError):setup.rotate_upload_key(args,keys_factory=forbidden)
    assert not args.output_dir.exists() and (clone/setup.STATE_NAME).read_bytes()==before


def test_finalize_commits_authoritative_state_before_any_hmac(prepared,monkeypatch):
    keys,_,_,pending,enrollment,final,_,_=prepared
    authority=setup.ledger_directory(pending['owner'])/setup.ledger_state_name(pending['offer'])
    real_outputs=setup.relay_outputs
    def outputs(owner,issued,volume,consumer):
        state=setup.read_json(authority,private=True)
        setup.validate_state(state,owner)
        assert state['active_upload_key_id']==enrollment['upload_key_id']
        return real_outputs(owner,issued,volume,consumer)
    monkeypatch.setattr(setup,'relay_outputs',outputs)
    setup.finalize_pairing(final,keys_factory=keys.factory)
    assert authority.read_bytes()==(final.output_dir/setup.STATE_NAME).read_bytes()
    assert authority.stat().st_mode & 0o777==0o600


def test_stale_backup_cannot_branch_history_with_fresh_ids(prepared,monkeypatch):
    keys,_,_,_,first,*_=prepared
    args,second=rotation_args(prepared)
    original_owner=args.owner_config
    backup=original_owner.parent.with_name('stale_backup');backup.mkdir(mode=0o700)
    for name in ('owner.json',setup.STATE_NAME):
        path=backup/name;path.write_bytes((original_owner.parent/name).read_bytes());path.chmod(0o600)
    setup.rotate_upload_key(args,keys_factory=keys.factory)
    authority=ledger_state_path(original_owner)
    before=authority.read_bytes()
    assert setup.read_json(authority)['used_upload_key_ids']==[first['upload_key_id'],second['upload_key_id']]
    fresh=second|{'upload_principal_id':uid(),'upload_key_id':uid()}
    args.enrollment.write_bytes(canonical(fresh));args.owner_config=backup/'owner.json'
    args.output_dir=backup/'forbidden-branch'
    ledger_before={p.name:p.read_bytes() for p in authority.parent.iterdir()}
    with monkeypatch.context() as scope:
        def forbidden(*args,**kw):pytest.fail('stale branch must reject before Keychain, ID reservation or HMAC')
        scope.setattr(setup.secrets,'token_bytes',forbidden)
        scope.setattr(setup,'reserve_upload_ids',forbidden)
        with pytest.raises(setup.SetupError,match='权威状态'):
            setup.rotate_upload_key(args,keys_factory=forbidden)
    assert not args.output_dir.exists() and authority.read_bytes()==before
    assert {p.name:p.read_bytes() for p in authority.parent.iterdir()}==ledger_before
    for name in setup.upload_markers(fresh):assert not (authority.parent/name).exists()
    args.owner_config=original_owner;args.output_dir=backup.parent/'main-third-rotation'
    reply=setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert reply['previous_upload_key_id']==second['upload_key_id']
    assert reply['revoked_upload_key_ids']==[first['upload_key_id'],second['upload_key_id']]
    assert authority.read_bytes()==(original_owner.parent/setup.STATE_NAME).read_bytes()
    assert setup.read_json(authority)['used_upload_key_ids']==[first['upload_key_id'],second['upload_key_id'],fresh['upload_key_id']]


@pytest.mark.parametrize('tamper',['missing','extra_field','owner_binding','valid_divergent_history','ledger_identity'])
def test_missing_or_tampered_authoritative_state_rejected_before_keys(prepared,monkeypatch,tamper):
    keys,*_=prepared
    args,_=rotation_args(prepared)
    authority=ledger_state_path(args.owner_config)
    value=setup.read_json(authority)
    if tamper=='missing':authority.unlink()
    else:
        if tamper=='extra_field':value['unexpected']=True
        elif tamper=='owner_binding':value['owner_sha256']='0'*64
        elif tamper=='ledger_identity':value['ledger_identity']['ino']+=1
        else:
            value['used_upload_principal_ids'].append(uid());value['used_upload_key_ids'].append(uid())
            value.update(active_upload_principal_id=value['used_upload_principal_ids'][-1],
                         active_upload_key_id=value['used_upload_key_ids'][-1],revoked_upload_key_ids=value['used_upload_key_ids'][:-1])
            setup.validate_state(value,setup.read_json(args.owner_config))
        authority.write_bytes(canonical(value))
    before={p.name:p.read_bytes() for p in authority.parent.iterdir()}
    def forbidden(*args,**kw):pytest.fail('invalid authoritative state must reject before Keychain, reservation or HMAC')
    monkeypatch.setattr(setup.secrets,'token_bytes',forbidden)
    monkeypatch.setattr(setup,'reserve_upload_ids',forbidden)
    with pytest.raises((setup.SetupError,FileNotFoundError)):
        setup.rotate_upload_key(args,keys_factory=forbidden)
    assert not args.output_dir.exists()
    assert {p.name:p.read_bytes() for p in authority.parent.iterdir()}==before


@pytest.mark.parametrize('interruption',['directory_fsync','replace_return','helper_return'])
def test_authority_post_replace_interrupt_retains_consumed_ids_without_hmac(prepared,monkeypatch,interruption):
    keys,*_=prepared
    args,issued=rotation_args(prepared)
    authority=ledger_state_path(args.owner_config)
    local=args.owner_config.parent/setup.STATE_NAME;old=local.read_bytes()
    real_replace,real_fsync,real_helper=os.replace,os.fsync,setup.replace_private
    replaced=[False]
    def replace(src,dst,**kw):
        result=real_replace(src,dst,**kw)
        if dst==authority.name:
            replaced[0]=True
            if interruption=='replace_return':raise KeyboardInterrupt()
        return result
    def fsync(fd):
        if replaced[0] and interruption=='directory_fsync':raise KeyboardInterrupt()
        return real_fsync(fd)
    def helper(fd,name,value):
        real_helper(fd,name,value)
        if name==authority.name and interruption=='helper_return':raise KeyboardInterrupt()
    with monkeypatch.context() as scope:
        scope.setattr(setup.os,'replace',replace);scope.setattr(setup.os,'fsync',fsync)
        scope.setattr(setup,'replace_private',helper)
        def forbidden(*args):pytest.fail('uncertain authority commit must not generate HMAC')
        scope.setattr(setup.secrets,'token_bytes',forbidden)
        with pytest.raises(setup.StateCommitUncertain):setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert local.read_bytes()==old
    assert setup.read_json(authority)['active_upload_key_id']==issued['upload_key_id']
    assert not list(args.output_dir.iterdir())
    for name in setup.upload_markers(issued):assert (authority.parent/name).is_file()
    # An unaligned local copy cannot consume even another fresh pair of IDs.
    fresh=issued|{'upload_principal_id':uid(),'upload_key_id':uid()}
    args.enrollment.write_bytes(canonical(fresh));args.output_dir=args.output_dir.with_name('unaligned-retry')
    def forbidden(*args,**kw):pytest.fail('unaligned local state must reject before protected keys')
    with pytest.raises(setup.SetupError,match='权威状态'):setup.rotate_upload_key(args,keys_factory=forbidden)
    assert not args.output_dir.exists()


def test_failed_rotation_preserves_other_warehouse_finalized_shared_outputs(prepared,monkeypatch):
    keys,initial,_,_,enrollment,*_=prepared
    args,_=rotation_args(prepared)
    other_dir=initial.output.parent/'other-warehouse-setup';other_dir.mkdir(mode=0o700)
    other_keys=MemoryKeys()
    other_args=SimpleNamespace(**(vars(initial)|{
        'root':other_dir/'warehouse','output':other_dir/'pending.json','warehouse_id':None,'epoch':None}))
    setup.prepare_offer(other_args,keys_factory=other_keys.factory)
    offer=setup.read_json(other_args.output)['offer']
    other_enrollment=enrollment|{
        'warehouse_id':offer['warehouse_id'],'pairing_epoch':offer['pairing_epoch'],'device_id':uid(),
        'device_signing_key_id':uid(),'device_public':b64(ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw()),
        'result_recipient_key_id':uid(),'result_recipient_public':b64(x25519.X25519PrivateKey.generate().public_key().public_bytes_raw()),
        'upload_principal_id':uid(),'upload_key_id':uid()}
    path=other_dir/'enrollment.json';path.write_bytes(canonical(other_enrollment))
    other_final=SimpleNamespace(pending=other_args.output,enrollment=path,volume_id=uid(),output_dir=args.output_dir)
    original=setup.write_outputs
    completed=[];saved={}
    def interleave(fd,outputs):
        if not completed:
            completed.append(True)
            reply=setup.finalize_pairing(other_final,keys_factory=other_keys.factory)
            assert reply['status']=='pairing-finalized'
            saved.update({p.name:p.read_bytes() for p in args.output_dir.iterdir()})
        return original(fd,outputs)
    monkeypatch.setattr(setup,'write_outputs',interleave)
    with pytest.raises(setup.StateCommitUncertain):setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert set(saved)=={'relay-config.json','upload-key.b64','owner.json',setup.STATE_NAME}
    assert {p.name:p.read_bytes() for p in args.output_dir.iterdir()}==saved
    assert setup.read_json(args.output_dir/'owner.json')['warehouse_id']==offer['warehouse_id']


def test_second_output_collision_cleans_only_rotation_owned_first_file(prepared,monkeypatch):
    keys,*_=prepared
    args,_=rotation_args(prepared)
    original=setup.write_new
    other_key=(b64(os.urandom(32))+'\n').encode()
    def compete(fd,name,raw):
        if name=='upload-key.b64':original(fd,name,other_key)
        return original(fd,name,raw)
    monkeypatch.setattr(setup,'write_new',compete)
    with pytest.raises(setup.StateCommitUncertain):setup.rotate_upload_key(args,keys_factory=keys.factory)
    assert {p.name:p.read_bytes() for p in args.output_dir.iterdir()}=={'upload-key.b64':other_key}
