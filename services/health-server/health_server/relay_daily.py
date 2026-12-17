"""Two device-bound ciphertext slots. No member identities or health dates at the relay."""
import hashlib

from .relay_crypto import (ADMIN_COMMON, canonical, decode_canonical, unb64,
                           valid_uuid, validate_signing_public)
from .relay_daily_crypto import IDS, MAX_PUBLISH, integer, verify_daily
from .relay_config import RelayConfigError
from .relay_queue import DAILY_SCHEMA, MIN_FREE, RelayError, daily_initialized

ADMIN = ADMIN_COMMON | {'grant_id', 'policy_version'}
KEYS = {'daily_signing_public', 'daily_signing_key_id', 'daily_recipient_key_id'}
QUOTA = 4*1024*1024


def rollback(queue):
    """Offline only, under runtime_lock. Never roll back a live authorization."""
    if not queue.config.family:
        raise RelayConfigError('family relay configuration required')
    with queue.transaction() as db:
        if not daily_initialized(db):
            return
        if db.execute('SELECT 1 FROM daily_grants WHERE revoked=0 LIMIT 1').fetchone():
            raise RelayConfigError('revoke daily access before rollback')
        # The grant is the retired principal. Keep its terminal version in the
        # event so old binaries can leave this audit record intact.
        db.execute("""INSERT INTO audit(action,principal_id,device_id,epoch,at)
                      SELECT 'daily.retired.'||policy_version,grant_id,device_id,pairing_epoch,?
                      FROM daily_grants g WHERE NOT EXISTS (
                          SELECT 1 FROM audit WHERE principal_id=g.grant_id AND action LIKE 'daily.retired.%')""",
                   (int(queue.clock()),))
        db.execute('DROP TABLE daily_grants')


def _initialize(db):
    if daily_initialized(db):
        return
    db.execute(DAILY_SCHEMA)
    db.execute("""INSERT INTO daily_grants(grant_id,device_id,pairing_epoch,policy_version,revoked)
                  SELECT principal_id,device_id,epoch,CAST(substr(action,15) AS INTEGER),1
                  FROM audit WHERE action LIKE 'daily.retired.%'""")


def manage(queue, headers, raw):
    action = decode_canonical(raw, 8192).get('action')
    if action not in ('enable','restrict','revoke'):
        raise RelayError(400)
    cmd = queue._admin_command(headers, raw, action, ADMIN | (KEYS if action=='enable' else set()),
                               8192, protocol='oha-daily-admin-v1', domain=b'OHA-DAILY-ADMIN-v1\n')
    dev, epoch, grant = (valid_uuid(cmd[k]) for k in ('device_id','pairing_epoch','grant_id'))
    version = integer(cmd['policy_version'])
    if action=='enable':
        public = unb64(cmd['daily_signing_public'], 32)
        validate_signing_public(public)
        sid, rid = (valid_uuid(cmd[k]) for k in IDS[-2:])
        if version != 1:
            raise RelayError(400)
    digest = hashlib.sha256(canonical({k:v for k,v in cmd.items() if k not in ('issued_at','nonce')})).hexdigest()
    request = cmd['request_id']
    with queue.transaction() as db:
        now = int(queue.clock())
        if abs(now-cmd['issued_at']) > 300:
            raise RelayError(400)
        db.execute('DELETE FROM nonces WHERE accepted_at<?', (now-600,))
        nonce = (cmd['warehouse_id'], queue.config.admin_key_id, cmd['nonce'])
        if not db.execute('INSERT OR IGNORE INTO nonces VALUES (?,?,?,?,?)', (*nonce,'admin',now)).rowcount:
            raise RelayError(409)
        _initialize(db)
        prior = db.execute('SELECT digest FROM admin_requests WHERE request_id=?', (request,)).fetchone()
        row = db.execute('SELECT * FROM daily_grants WHERE grant_id=?', (grant,)).fetchone()
        if (prior and (prior[0]!=digest or not row)) or (row and (row['device_id'],row['pairing_epoch'])!=(dev,epoch)):
            raise RelayError(409)
        if not prior and not (row and row['revoked']):
            if action == 'revoke':
                # A revoke can race the very first enable. Fence that ID forever.
                db.execute("""INSERT INTO daily_grants(grant_id,device_id,pairing_epoch,policy_version,revoked)
                              VALUES (?,?,?,?,1) ON CONFLICT(grant_id) DO UPDATE SET revoked=1,
                              policy_version=max(policy_version,excluded.policy_version),
                              current_body=NULL,history_body=NULL""", (grant,dev,epoch,version))
            elif action == 'enable':
                pairing = queue._pairing(db, dev, epoch)
                if (len({sid, rid, pairing.device_signing_key_id, pairing.receipt_key_id,
                         pairing.recipient_key_id, queue.config.admin_key_id}) != 6 or
                        public in (pairing.device_public, pairing.receipt_public, pairing.recipient_public,
                                   queue.config.admin_public_key)):
                    raise RelayError(400)
                if row or db.execute('SELECT 1 FROM daily_grants WHERE revoked=0 AND device_id=? AND pairing_epoch=?',
                                     (dev,epoch)).fetchone():
                    raise RelayError(409)
                db.execute("""INSERT INTO daily_grants(grant_id,device_id,pairing_epoch,policy_version,
                              daily_signing_public,daily_signing_key_id,daily_recipient_key_id)
                              VALUES (?,?,?,?,?,?,?)""", (grant,dev,epoch,version,public,sid,rid))
            else:
                queue._pairing(db, dev, epoch)
                if not row or version <= row['policy_version']:
                    raise RelayError(409)
                db.execute('UPDATE daily_grants SET policy_version=?,current_body=NULL,history_body=NULL WHERE grant_id=?',
                           (version,grant))
            db.execute('INSERT INTO admin_requests VALUES (?,?,200)', (request,digest))
            db.execute('INSERT INTO audit(action,device_id,epoch,at) VALUES (?,?,?,?)',
                       ('daily.'+action,dev,epoch,now))
            row = db.execute('SELECT * FROM daily_grants WHERE grant_id=?', (grant,)).fetchone()
        return dict(request_id=request, warehouse_id=cmd['warehouse_id'], device_id=dev, pairing_epoch=epoch,
                    grant_id=grant, policy_version=row['policy_version'], status='revoked' if row['revoked'] else 'active')


def _active(db, device, epoch):
    if not daily_initialized(db):
        raise RelayError(403)
    row = db.execute('SELECT * FROM daily_grants WHERE device_id=? AND pairing_epoch=? AND revoked=0',
                     (device,epoch)).fetchone()
    if not row:
        raise RelayError(403)
    return row


def read(queue, credential, slot):
    with queue.transaction(write=False) as db:
        queue._authorize(db,credential,'upload')
        row = _active(db, credential.device_id, credential.pairing_epoch)
        now = int(queue.clock())
        if row['current_body'] is None or row['current_exp'] <= now or row[slot+'_exp'] <= now:
            return None
        return row[slot+'_body']


def _check_revision(row, slot, head, digest):
    last = row[slot+'_rev']
    if (head['revision'] < last or (head['revision'] == last and
            (digest != row[slot+'_hash'] or row[slot+'_body'] is None))):
        raise RelayError(409)


def publish(queue, credential, raw):
    obj = decode_canonical(raw, MAX_PUBLISH)
    if (set(obj) != {'current','history'} or not isinstance(obj['current'],dict)
            or not isinstance(obj['current'].get('header'),dict)
            or (obj['history'] is not None and not isinstance(obj['history'],dict))):
        raise RelayError(400)
    head = obj['current']['header']
    dev, epoch = (valid_uuid(head.get(k)) for k in ('device_id','pairing_epoch'))
    # Do the expensive JCS and signature checks outside the queue writer lock.
    with queue.transaction(write=False) as db:
        queue._authorize(db, credential, 'consumer')
        row = _active(db, dev, epoch)
        binding = {k:row[k] for k in (*IDS[1:],'policy_version')}
        binding['warehouse_id'] = queue.config.warehouse_id
        if head.get('policy_version') != row['policy_version']:
            raise RelayError(409)
    blobs, digests, headers = {}, {}, {}
    for slot, value in obj.items():
        if value is not None:
            blob = canonical(value)
            headers[slot] = verify_daily(blob,binding,row['daily_signing_public'],slot,int(queue.clock()))
            blobs[slot], digests[slot] = blob, hashlib.sha256(blob).hexdigest()
    with queue.transaction() as db:
        queue._authorize(db,credential,'consumer')
        queue._pairing(db,dev,epoch)
        live = _active(db,dev,epoch)
        now = int(queue.clock())
        if live['grant_id'] != row['grant_id'] or live['policy_version'] != row['policy_version']:
            raise RelayError(409)
        for slot, h in headers.items():
            if h['expires_at'] <= now or h['issued_at'] > now+300:
                raise RelayError(409)
            _check_revision(live,slot,h,digests[slot])
        ref = head['history_ref']
        history = blobs.get('history')
        if history is not None:
            if ref != dict(revision=headers['history']['revision'],sha256=digests['history']):
                raise RelayError(409)
        elif ref:
            if (live['history_body'] is None or live['history_exp']<=now
                    or ref!=dict(revision=live['history_rev'],sha256=live['history_hash'])):
                raise RelayError(409)
            history = live['history_body']
        grant = live['grant_id']
        used = db.execute("""SELECT coalesce(sum(coalesce(length(current_body),0)+
                             coalesce(length(history_body),0)),0) FROM daily_grants WHERE grant_id!=?""",
                          (grant,)).fetchone()[0]
        size = len(blobs['current'])+len(history or b'')
        if used+size > QUOTA or queue.free_bytes() < MIN_FREE+2*(size+8192):
            raise RelayError(507)
        db.execute("""UPDATE daily_grants SET current_body=?,current_rev=?,current_hash=?,current_exp=?,
                      history_body=?,history_rev=?,history_hash=?,history_exp=? WHERE grant_id=?""",
                   (blobs['current'], head['revision'], digests['current'], head['expires_at'], history,
                    headers.get('history',{}).get('revision',live['history_rev']),
                    digests.get('history',live['history_hash']),
                    headers.get('history',{}).get('expires_at',live['history_exp']), grant))
        return dict(grant_id=grant,policy_version=head['policy_version'], revision=head['revision'],
                    current_sha256=digests['current'])
