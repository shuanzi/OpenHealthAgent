"""个人 Relay 的可信本地配对；不访问云端，秘密只经 stdin/stdout 管道或 0600 文件。"""
import argparse
from contextlib import ExitStack, contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import stat
import sys
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))

from health_server.mac_config import MacConfig, PERSONAL_RESULTS_PROFILE as MAC_PROFILE, relay_origin
from health_server.mac_keys import NativeKeys
from health_server.relay_config import RelayConfig, PERSONAL_RESULTS_PROFILE as RELAY_PROFILE, parse_pairing
from health_server.relay_crypto import b64, canonical, unb64, valid_uuid, validate_signing_public

PURPOSES = ('warehouse', 'recipient', 'receipt', 'consumer', 'worker', 'result_signing')
PUBLIC_PURPOSES = ('recipient', 'receipt', 'result_signing')
ENROLLMENT_FIELDS = {'protocol', 'warehouse_id', 'pairing_epoch', 'device_id', 'device_signing_key_id',
                     'device_public', 'upload_principal_id', 'upload_key_id',
                     'result_recipient_key_id', 'result_recipient_public'}
OFFER_FIELDS = {'protocol', 'origin', 'warehouse_id', 'pairing_epoch'} | {
    purpose + suffix for purpose in PUBLIC_PURPOSES for suffix in ('_key_id', '_public')}
OWNER_FIELDS = {'profile', 'synthetic_only', 'root', 'warehouse_id', 'key_ids', 'consumer_principal_id',
                'relay_origin', 'helper', 'port', 'pairings'}
PENDING_FIELDS = {'protocol', 'owner', 'owner_sha256', 'offer', 'offer_sha256', 'allow_loopback_http',
                  'ready', 'ledger_identity', 'pending_sha256'}
STATE_NAME = 'pairing-state.json'
STATE_FIELDS = {'owner_sha256', 'used_upload_principal_ids', 'used_upload_key_ids',
                'revoked_upload_key_ids', 'active_upload_principal_id', 'active_upload_key_id', 'ledger_identity'}


class SetupError(ValueError):
    pass


class StateCommitUncertain(SetupError):
    def __init__(self, message='无法确认状态未提交；保留密钥和匹配输出，请先核对本地状态，勿重复签发。'):
        super().__init__(message)


def require(condition, message='个人配对配置校验失败'):
    if not condition:
        raise SetupError(message)


def uid():
    return str(uuid.uuid4())


def digest(value):
    return hashlib.sha256(canonical(value)).hexdigest()


def pending_digest(value):
    return digest({name:item for name,item in value.items() if name != 'pending_sha256'})


def strict_json(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result)
            result[key] = value
        return result
    require(len(raw) <= 65536)
    return json.loads(raw, object_pairs_hook=unique)


def read_stream(stream, *, private=False):
    info = os.fstat(stream.fileno())
    require(stat.S_ISREG(info.st_mode) and info.st_size <= 65536)
    if private:
        require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600)
    return strict_json(stream.read(65537))


def read_json(path, *, private=False):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, 'rb') as stream:
        return read_stream(stream, private=private)


def read_json_at(dir_fd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    with os.fdopen(fd, 'rb') as stream:
        return read_stream(stream, private=True)


def unlink_at(dir_fd, name):
    try:
        os.unlink(name, dir_fd=dir_fd)
    except FileNotFoundError:
        pass


def write_new(dir_fd, name, raw):
    require(Path(name).name == name and name not in ('.', '..'))
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dir_fd)
    try:
        with os.fdopen(fd, 'wb') as stream:
            os.fchmod(stream.fileno(), 0o600)
            stream.write(raw)
            stream.flush()
            os.fsync(stream.fileno())
    except BaseException:
        unlink_at(dir_fd, name)
        raise


def replace_private(dir_fd, name, value):
    temp = '.' + name + '.' + uid()
    created = False
    replaced = False
    try:
        write_new(dir_fd, temp, canonical(value))
        created = True
        os.replace(temp, name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        replaced = True
        created = False
        try:
            os.fsync(dir_fd)
        except BaseException:
            raise StateCommitUncertain() from None
    finally:
        if created and not replaced:
            unlink_at(dir_fd, temp)


def disk_state_unchanged(dir_fd, name, expected):
    try:
        current = read_json_at(dir_fd, name)
        return current == expected and ('ready' not in expected or current.get('ready') is False)
    except BaseException:
        return False


@contextmanager
def private_directory(path, *, create=False):
    path = Path(path).absolute()
    created = False
    if create:
        path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.mkdir(path, 0o700)
            created = True
        except FileExistsError:
            pass
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
                and not stat.S_IMODE(info.st_mode) & 0o077)
        if created:
            os.fchmod(fd, 0o700)
        yield fd
    finally:
        os.close(fd)


@contextmanager
def open_no_symlink_directory(path, *, create=False):
    path = Path(path)
    require(path.is_absolute() and path.anchor == '/' and len(path.parts) > 1
            and all(part not in ('.', '..') for part in path.parts[1:]))
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    current = os.open('/', flags)
    try:
        for index, part in enumerate(path.parts[1:]):
            last = index == len(path.parts) - 2
            created = False
            if last and create:
                try:
                    os.mkdir(part, 0o700, dir_fd=current)
                    created = True
                except FileExistsError:
                    pass
            child = os.open(part, flags, dir_fd=current)
            previous, current = current, child
            os.close(previous)
            info = os.fstat(current)
            require(stat.S_ISDIR(info.st_mode))
            if last:
                # System ancestors need not be private; the target must be.
                require(info.st_uid == os.getuid() and not stat.S_IMODE(info.st_mode) & 0o077)
                if created:
                    os.fchmod(current, 0o700)
        yield current
    finally:
        os.close(current)


def require_directory_identity(path, dir_fd):
    """An outcome check only; all actual file operations use the pinned fd."""
    current = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        expected, actual = os.fstat(dir_fd), os.fstat(current)
        require((expected.st_dev, expected.st_ino) == (actual.st_dev, actual.st_ino))
    finally:
        os.close(current)


def remove_outputs(dir_fd, names):
    for name in names:
        unlink_at(dir_fd, name)
    os.fsync(dir_fd)


def write_outputs(dir_fd, outputs):
    require(not os.listdir(dir_fd))
    created = []
    try:
        for name, raw in outputs.items():
            write_new(dir_fd, name, raw)
            created.append(name)
        os.fsync(dir_fd)
    except BaseException:
        remove_outputs(dir_fd, created)
        raise


@contextmanager
def locked_json_at(dir_fd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    with os.fdopen(fd, 'rb') as stream:
        fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield read_stream(stream, private=True)


def ledger_directory(owner):
    root = Path(owner['root'])
    require(root.is_absolute() and root.parent != root)
    return root.parent / ('.' + root.name + '.oha-setup-ledger')


@contextmanager
def locked_setup_ledger(dir_fd, name='.lock'):
    fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=dir_fd)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def directory_identity(dir_fd):
    info = os.fstat(dir_fd)
    return {'dev':info.st_dev, 'ino':info.st_ino}


def require_ledger_identity(dir_fd, identity):
    require(isinstance(identity,dict) and set(identity) == {'dev','ino'}
            and all(type(value) is int for value in identity.values())
            and identity == directory_identity(dir_fd), '准备期账本目录身份不匹配，拒绝签发。')


def prepared_marker(offer):
    binding = {name:offer[name] for name in ('warehouse_id','pairing_epoch')}
    return '.offer-prepared-' + digest(binding) + '.json'


def prepared_record(offer_sha256, owner_sha256, identity):
    return {'offer_sha256':offer_sha256,'owner_sha256':owner_sha256,'ledger_identity':identity}


def require_prepared_record(dir_fd, offer, owner_sha256, identity):
    require_ledger_identity(dir_fd, identity)
    require(read_json_at(dir_fd,prepared_marker(offer)) == prepared_record(digest(offer),owner_sha256,identity),
            '账本准备凭证缺失或不匹配，拒绝签发。')


def upload_markers(enrollment):
    return ['.upload-principal-'+enrollment['upload_principal_id']+'.json',
            '.upload-key-'+enrollment['upload_key_id']+'.json']


def require_unused_upload_ids(dir_fd, enrollment):
    for name in upload_markers(enrollment):
        require_unconsumed(dir_fd,name,'上传凭据 ID 已预占或消费，拒绝重复签发。')


def reserve_upload_ids(dir_fd, owner, enrollment):
    require_unused_upload_ids(dir_fd,enrollment)
    body = canonical({'owner_sha256':digest(owner), 'upload_principal_id':enrollment['upload_principal_id'],
                      'upload_key_id':enrollment['upload_key_id']})
    created = []
    try:
        for name in upload_markers(enrollment):
            write_new(dir_fd,name,body)
            created.append(name)
        os.fsync(dir_fd)
    except BaseException:
        remove_outputs(dir_fd,created)  # No HMAC or owner state has been created yet.
        raise
    return created


def validate_x25519(raw):
    prime = 2**255 - 19
    require(isinstance(raw, bytes) and len(raw) == 32 and not raw[31] & 0x80
            and int.from_bytes(raw, 'little') < prime)
    # Canonical coordinates only; exchange additionally rejects low-order points.
    public = x25519.X25519PublicKey.from_public_bytes(raw)
    x25519.X25519PrivateKey.generate().exchange(public)


def validate_ed25519_public(raw):
    validate_signing_public(raw)
    prime = 2**255 - 19
    d = (-121665 * pow(121666, prime - 2, prime)) % prime
    y = int.from_bytes(raw, 'little') & (2**255 - 1)
    u, v = (y*y - 1) % prime, (d*y*y + 1) % prime
    x2 = (u * pow(v, prime - 2, prime)) % prime
    require(x2 != 0 and pow(x2, (prime - 1) // 2, prime) == 1)
    ed25519.Ed25519PublicKey.from_public_bytes(raw)


def validate_offer(offer, owner, allow_loopback_http):
    require(isinstance(offer, dict) and set(offer) == OFFER_FIELDS
            and offer['protocol'] == 'oha-relay-pairing-v2')
    require(type(allow_loopback_http) is bool)
    origin = relay_origin(offer['origin'])
    require(origin.startswith('https://') or (allow_loopback_http and origin.startswith('http://127.0.0.1:')))
    valid_uuid(offer['warehouse_id']); valid_uuid(offer['pairing_epoch'])
    require(set(owner) == OWNER_FIELDS - {'pairings'}
            and owner['profile'] == MAC_PROFILE and owner['synthetic_only'] is False
            and owner['warehouse_id'] == offer['warehouse_id'] and owner['relay_origin'] == origin)
    require(set(owner['key_ids']) == set(PURPOSES) and len(set(owner['key_ids'].values())) == len(PURPOSES))
    for key_id in owner['key_ids'].values():
        valid_uuid(key_id)
    valid_uuid(owner['consumer_principal_id'])
    public = []
    for purpose in PUBLIC_PURPOSES:
        require(offer[purpose + '_key_id'] == owner['key_ids'][purpose])
        public.append(unb64(offer[purpose + '_public'], 32))
    require(len(set(public)) == 3)
    validate_x25519(public[0])
    validate_ed25519_public(public[1]); validate_ed25519_public(public[2])


def pairing_from_enrollment(offer, enrollment, owner):
    require(isinstance(enrollment, dict) and set(enrollment) == ENROLLMENT_FIELDS
            and enrollment['protocol'] == 'oha-relay-device-enrollment-v2')
    for name in ENROLLMENT_FIELDS - {'protocol', 'device_public', 'result_recipient_public'}:
        valid_uuid(enrollment[name])
    require(all(enrollment[name] == offer[name] for name in ('warehouse_id', 'pairing_epoch')))
    ids = list(owner['key_ids'].values()) + [enrollment[name] for name in (
        'device_signing_key_id', 'result_recipient_key_id', 'upload_key_id')]
    require(len(set(ids)) == len(ids))
    require(enrollment['upload_principal_id'] != owner['consumer_principal_id'])
    public = [unb64(offer[p + '_public'], 32) for p in PUBLIC_PURPOSES]
    public += [unb64(enrollment[name], 32) for name in ('device_public', 'result_recipient_public')]
    require(len(set(public)) == 5)
    validate_x25519(public[0]); validate_x25519(public[4])
    require(int.from_bytes(public[0], 'little') != int.from_bytes(public[4], 'little'))
    for raw in public[1:4]:
        validate_ed25519_public(raw)
    pairing = {name: offer[name] for name in OFFER_FIELDS - {'protocol', 'origin'}}
    pairing.update({name: enrollment[name] for name in (
        'device_id', 'device_signing_key_id', 'device_public', 'result_recipient_key_id', 'result_recipient_public')})
    parse_pairing(pairing)
    return pairing


def prepare_offer(args, *, keys_factory=NativeKeys):
    root = Path(args.root)
    require(root.is_absolute() and not root.is_symlink())
    resolved_root = root.resolve()
    warehouse = valid_uuid(args.warehouse_id) if args.warehouse_id else uid()
    epoch = valid_uuid(args.epoch) if args.epoch else uid()
    ids = {purpose: uid() for purpose in PURPOSES}
    owner = dict(profile=MAC_PROFILE, synthetic_only=False, root=str(resolved_root), warehouse_id=warehouse,
                 key_ids=ids, consumer_principal_id=uid(), relay_origin=relay_origin(args.origin),
                 helper=str(args.helper), port=args.port)
    # Reject local path/origin/port errors before allocating protected keys.
    require(Path(args.root).is_absolute() and Path(args.helper).is_absolute())
    require(type(args.port) is int and 1024 <= args.port <= 65535)
    require(owner['relay_origin'].startswith('https://') or (
        args.allow_loopback_http and owner['relay_origin'].startswith('http://127.0.0.1:')))
    for path in (resolved_root, Path(args.helper).resolve()):
        require(not any(part.casefold() in ('containers', 'group containers') for part in path.parts))
    require(not any(part.casefold().endswith('.app') for part in resolved_root.parts))
    ledger_directory(owner)
    pending = dict(protocol='oha-personal-relay-setup-v1', owner=owner, owner_sha256=digest(owner), offer={}, offer_sha256='',
                   allow_loopback_http=args.allow_loopback_http, ready=False, ledger_identity=None)
    pending['pending_sha256'] = pending_digest(pending)
    old_pending = dict(pending)
    output = Path(args.output)
    with private_directory(output.parent) as dir_fd, ExitStack() as ledger_scope:
        # Persist recovery identifiers before allocating any protected key.
        write_new(dir_fd, output.name, canonical(pending))
        os.fsync(dir_fd)
        created = []
        ledger_fd = None
        preparation = None
        try:
            keys = keys_factory(args.helper, warehouse, scope='personal')
            offer = dict(protocol='oha-relay-pairing-v2', origin=owner['relay_origin'],
                         warehouse_id=warehouse, pairing_epoch=epoch)
            for purpose, key_id in ids.items():
                created.append((purpose, key_id))
                keys.create(purpose, key_id)
                if purpose in PUBLIC_PURPOSES:
                    offer[purpose + '_key_id'] = key_id
                    offer[purpose + '_public'] = b64(keys.public(purpose, key_id))
            validate_offer(offer, owner, args.allow_loopback_http)
            ledger_fd = ledger_scope.enter_context(open_no_symlink_directory(ledger_directory(owner),create=True))
            ledger_scope.enter_context(locked_setup_ledger(ledger_fd))
            identity = directory_identity(ledger_fd)
            name = prepared_marker(offer)
            write_new(ledger_fd,name,canonical(prepared_record(digest(offer),pending['owner_sha256'],identity)))
            preparation = name
            os.fsync(ledger_fd)
            pending.update(offer=offer, offer_sha256=digest(offer), ready=True, ledger_identity=identity)
            pending['pending_sha256'] = pending_digest(pending)
            require_directory_identity(output.parent, dir_fd)
            replace_private(dir_fd, output.name, pending)
        except StateCommitUncertain:
            raise  # The ready record was replaced; preserve its protected keys.
        except BaseException:
            if not disk_state_unchanged(dir_fd, output.name, old_pending):
                raise StateCommitUncertain() from None
            cleanup_failed = False
            for purpose, key_id in reversed(created):
                try:
                    keys.delete(purpose, key_id)
                except Exception:
                    cleanup_failed = True
            if not cleanup_failed:
                if preparation is not None:
                    unlink_at(ledger_fd,preparation)
                    os.fsync(ledger_fd)
                unlink_at(dir_fd, output.name)
                os.fsync(dir_fd)
            raise
    return {'status': 'offer-prepared', 'offer_sha256': pending['offer_sha256']}


def load_owner_keys(owner, keys_factory):
    keys = keys_factory(Path(owner['helper']), owner['warehouse_id'], scope='personal')
    for purpose in PUBLIC_PURPOSES:
        require(b64(keys.public(purpose, owner['key_ids'][purpose])) == owner['pairings'][0][purpose + '_public'])
    consumer = keys.load('consumer', owner['key_ids']['consumer'])
    require(isinstance(consumer, bytes) and len(consumer) == 32)
    return consumer


def relay_outputs(owner, enrollment, volume_id, consumer):
    upload = secrets.token_bytes(32)
    require(len(upload) == 32 and upload != consumer)
    relay = dict(profile=RELAY_PROFILE, synthetic_only=False, warehouse_id=owner['warehouse_id'],
                 volume_id=valid_uuid(volume_id), pairings=owner['pairings'], credentials=[
                     dict(role='upload', warehouse_id=owner['warehouse_id'],
                          device_id=enrollment['device_id'], pairing_epoch=enrollment['pairing_epoch'],
                          principal_id=enrollment['upload_principal_id'], key_id=enrollment['upload_key_id'], secret=b64(upload)),
                     dict(role='consumer', warehouse_id=owner['warehouse_id'],
                          principal_id=owner['consumer_principal_id'], key_id=owner['key_ids']['consumer'], secret=b64(consumer))])
    RelayConfig.from_mapping(relay, Path('/data/queue'))
    return {'relay-config.json': canonical(relay), 'upload-key.b64': (b64(upload) + '\n').encode()}


def initial_state(owner, enrollment, identity):
    return dict(owner_sha256=digest(owner), used_upload_principal_ids=[enrollment['upload_principal_id']],
                used_upload_key_ids=[enrollment['upload_key_id']], revoked_upload_key_ids=[],
                active_upload_principal_id=enrollment['upload_principal_id'], active_upload_key_id=enrollment['upload_key_id'],
                ledger_identity=identity)


def ledger_state_name(offer):
    binding = {name:offer[name] for name in ('warehouse_id', 'pairing_epoch')}
    return '.pairing-state-' + digest(binding) + '.json'


def validate_state(state, owner):
    require(set(state) == STATE_FIELDS and state['owner_sha256'] == digest(owner))
    principals, keys = state['used_upload_principal_ids'], state['used_upload_key_ids']
    require(isinstance(principals, list) and isinstance(keys, list) and len(principals) == len(keys) > 0)
    for value in principals + keys:
        valid_uuid(value)
    require(len(set(principals)) == len(principals) and len(set(keys)) == len(keys)
            and state['active_upload_principal_id'] == principals[-1]
            and state['active_upload_key_id'] == keys[-1]
            and state['revoked_upload_key_ids'] == keys[:-1]
            and owner['consumer_principal_id'] not in principals
            and not set(owner['key_ids'].values()).intersection(keys))


def consumption_marker(pending):
    binding = {name: pending['offer'][name] for name in ('warehouse_id', 'pairing_epoch')}
    return '.pairing-consumed-' + digest(binding) + '.json'


def require_unconsumed(dir_fd, marker, message='此 offer 已消费或前次签发中断；只读拒绝重复 finalize，请核对原输出。'):
    try:
        os.stat(marker, dir_fd=dir_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    raise SetupError(message)


def finalize_pairing(args, *, keys_factory=NativeKeys):
    pending_path = Path(args.pending).absolute()
    output_path = Path(args.output_dir).absolute()
    with private_directory(pending_path.parent) as pending_fd, locked_json_at(pending_fd, pending_path.name) as pending:
        require(set(pending) == PENDING_FIELDS and pending['protocol'] == 'oha-personal-relay-setup-v1'
                and pending['ready'] is True and pending['offer_sha256'] == digest(pending['offer'])
                and pending['owner_sha256'] == digest(pending['owner'])
                and pending['pending_sha256'] == pending_digest(pending))
        offer, owner = pending['offer'], pending['owner']
        validate_offer(offer, owner, pending['allow_loopback_http'])
        marker = consumption_marker(pending)
        require_unconsumed(pending_fd, marker)
        ledger_path = ledger_directory(owner)
        with open_no_symlink_directory(ledger_path, create=False) as ledger_fd, ExitStack() as ledger_scope:
            require_ledger_identity(ledger_fd, pending['ledger_identity'])
            ledger_scope.enter_context(locked_setup_ledger(ledger_fd))
            require_prepared_record(ledger_fd,offer,pending['owner_sha256'],pending['ledger_identity'])
            for fd in (ledger_fd, pending_fd):
                require_unconsumed(fd, marker)
            enrollment = read_json(args.enrollment)
            owner = owner | {'pairings': [pairing_from_enrollment(offer, enrollment, owner)]}
            MacConfig.from_mapping(owner)
            valid_uuid(args.volume_id)
            consumer = load_owner_keys(owner, keys_factory)
            state = initial_state(owner, enrollment, pending['ledger_identity'])
            with private_directory(output_path, create=True) as output_fd:
                require(not os.listdir(output_fd))
                require_directory_identity(pending_path.parent, pending_fd)
                with open_no_symlink_directory(ledger_path) as current:
                    old, actual = os.fstat(ledger_fd), os.fstat(current)
                    require((old.st_dev, old.st_ino) == (actual.st_dev, actual.st_ino))
                # This warehouse-adjacent ledger is stable even if pending is copied.
                marker_body = canonical({'offer_sha256':pending['offer_sha256'],
                                        'owner_sha256':pending['owner_sha256'], 'output_dir':str(output_path)})
                for fd in (ledger_fd, pending_fd):
                    write_new(fd, marker, marker_body)
                    os.fsync(fd)
                reserve_upload_ids(ledger_fd,owner,enrollment)
                write_new(ledger_fd, ledger_state_name(offer), canonical(state))
                os.fsync(ledger_fd)
                outputs = relay_outputs(owner, enrollment, args.volume_id, consumer)
                outputs.update({'owner.json': canonical(owner), STATE_NAME: canonical(state)})
                write_outputs(output_fd, outputs)
                try:
                    require_directory_identity(output_path, output_fd)
                except BaseException:
                    remove_outputs(output_fd, outputs)
                    raise
    return {'status': 'pairing-finalized', 'synthetic_only': False}


def rotate_upload_key(args, *, keys_factory=NativeKeys):
    owner_path = Path(args.owner_config).absolute()
    output_path = Path(args.output_dir).absolute()
    with private_directory(owner_path.parent) as owner_fd, locked_setup_ledger(owner_fd, '.pairing-state.lock'), \
            locked_json_at(owner_fd, owner_path.name) as owner, ExitStack() as ledger_scope:
        MacConfig.from_mapping(owner)
        require(owner['profile'] == MAC_PROFILE and owner['synthetic_only'] is False)
        ledger_fd = ledger_scope.enter_context(open_no_symlink_directory(ledger_directory(owner), create=False))
        ledger_scope.enter_context(locked_setup_ledger(ledger_fd))
        state = read_json_at(owner_fd, STATE_NAME)
        validate_state(state, owner)
        pairing = owner['pairings'][0]
        offer = {name: pairing[name] for name in OFFER_FIELDS - {'protocol', 'origin'}}
        offer.update(protocol='oha-relay-pairing-v2', origin=owner['relay_origin'])
        template = {name:value for name,value in owner.items() if name != 'pairings'}
        require_prepared_record(ledger_fd, offer, digest(template), state['ledger_identity'])
        authority_name = ledger_state_name(offer)
        ledger_state = read_json_at(ledger_fd, authority_name)
        validate_state(ledger_state, owner)
        require(state == ledger_state, '本地配对状态与仓库共享账本权威状态不一致，拒绝分支轮换；请先核对本地状态。')
        enrollment = read_json(args.enrollment)
        require(pairing_from_enrollment(offer, enrollment, owner) == pairing)
        require(enrollment['upload_principal_id'] not in state['used_upload_principal_ids']
                and enrollment['upload_key_id'] not in state['used_upload_key_ids'])
        require_unused_upload_ids(ledger_fd, enrollment)
        valid_uuid(args.volume_id)
        consumer = load_owner_keys(owner, keys_factory)
        previous_principal, previous_key = state['active_upload_principal_id'], state['active_upload_key_id']
        new_state = state | {
            'used_upload_principal_ids':state['used_upload_principal_ids'] + [enrollment['upload_principal_id']],
            'used_upload_key_ids':state['used_upload_key_ids'] + [enrollment['upload_key_id']],
            'revoked_upload_key_ids':state['used_upload_key_ids'],
            'active_upload_principal_id':enrollment['upload_principal_id'], 'active_upload_key_id':enrollment['upload_key_id']}
        validate_state(new_state, owner)
        with private_directory(output_path, create=True) as output_fd:
            require(not os.listdir(output_fd))
            require_directory_identity(owner_path.parent, owner_fd)
            require_directory_identity(output_path, output_fd)
            reservations = reserve_upload_ids(ledger_fd, owner, enrollment)
            try:
                # The shared authority advances before any local copy or HMAC.
                replace_private(ledger_fd, authority_name, new_state)
            except StateCommitUncertain:
                raise StateCommitUncertain('上传 ID 可能已消耗，尚未生成 HMAC；请核对状态并从手机更新登记获取全新 ID 后重试。') from None
            except BaseException:
                if not disk_state_unchanged(ledger_fd, authority_name, ledger_state):
                    raise StateCommitUncertain('无法确认上传 ID 未消耗，尚未生成 HMAC；请核对状态并从手机更新登记获取全新 ID 后重试。') from None
                remove_outputs(ledger_fd, reservations)
                raise
            try:
                replace_private(owner_fd, STATE_NAME, new_state)
            except BaseException:
                raise StateCommitUncertain('仓库权威状态已推进，无法确认本地状态已同步，尚未生成 HMAC；请先核对权威状态与本地状态，勿从旧副本继续轮换。') from None
            outputs = {}
            written = False
            try:
                outputs = relay_outputs(owner, enrollment, args.volume_id, consumer)
                write_outputs(output_fd, outputs)
                written = True
                require_directory_identity(output_path, output_fd)
            except BaseException:
                try:
                    if written:
                        remove_outputs(output_fd, outputs)
                finally:
                    raise StateCommitUncertain('上传 ID 已消耗；请核对输出清理情况，并从手机更新登记获取全新 ID 后重试。') from None
    return {'status': 'upload-key-rotated', 'synthetic_only': False,
            'previous_upload_principal_id':previous_principal, 'previous_upload_key_id':previous_key,
            'revoked_upload_key_ids':new_state['revoked_upload_key_ids']}


def main(argv=None, *, keys_factory=NativeKeys):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    prepare = commands.add_parser('prepare-offer', help='生成独立个人密钥与可信 offer')
    prepare.add_argument('--origin', required=True)
    prepare.add_argument('--root', type=Path, required=True)
    prepare.add_argument('--helper', type=Path, required=True)
    prepare.add_argument('--port', type=int, required=True)
    prepare.add_argument('--output', type=Path, required=True)
    prepare.add_argument('--warehouse-id'); prepare.add_argument('--epoch')
    prepare.add_argument('--allow-loopback-http', action='store_true')
    finalize = commands.add_parser('finalize-pairing', help='核对手机登记并输出个人配置')
    finalize.add_argument('--pending', type=Path, required=True)
    finalize.add_argument('--enrollment', type=Path, required=True)
    rotate = commands.add_parser('rotate-upload-key', help='保持仓库与公钥，更新上传凭据')
    rotate.add_argument('--owner-config', type=Path, required=True)
    rotate.add_argument('--enrollment', type=Path, required=True)
    for command in (finalize, rotate):
        command.add_argument('--volume-id', required=True)
        command.add_argument('--output-dir', type=Path, required=True)
    args = parser.parse_args(argv)
    action = {'prepare-offer': prepare_offer, 'finalize-pairing': finalize_pairing,
              'rotate-upload-key': rotate_upload_key}[args.command]
    try:
        result = action(args, keys_factory=keys_factory)
    except SetupError as error:
        print(str(error), file=sys.stderr)
        return 1
    except Exception:
        print('个人 Relay 设置失败；检查本地输入、私有目录权限及个人作用域签名桥接器。', file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
