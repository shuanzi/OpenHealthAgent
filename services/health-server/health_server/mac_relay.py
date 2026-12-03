"""Pinned outbound relay client and the trusted owner's sequential pull loop."""
import errno
import hashlib
import hmac
import json
import time
from email.utils import parsedate_to_datetime
import uuid

from .ingest import IngestValidationError,IngestConflictError
from .mac_config import MacConfigError,relay_origin
from .mac_keys import KeyUnavailable
from .mac_store import IntakeAttempt,MacConflict,driver,LeaseExpired,PairingPending
from .mac_http import exchange,HTTPUnavailable
from .relay_crypto import (b64,canonical,valid_uuid,ProtocolError,decode_object,
                           RELAY_ADMIN_DOMAIN,RELAY_ADMIN_PROTOCOL)


class RelayUnavailable(Exception):
    def __init__(self,status=None):
        super().__init__('relay operation unavailable');self.status=status


class RelayAdminPairingNotFound(RelayUnavailable):
    """The pinned Relay's authenticated revoke found no matching epoch."""


def is_transient_storage_error(error):
    if isinstance(error,OSError):
        return error.errno in (errno.EAGAIN,errno.EBUSY,errno.EDQUOT,errno.EINTR,errno.EIO,errno.ENOSPC)
    module=driver()
    code=getattr(error,'sqlite_errorcode',None)
    return type(code) is int and (code & 0xff) in (
        module.SQLITE_BUSY,module.SQLITE_LOCKED,module.SQLITE_FULL,module.SQLITE_IOERR)


class RelayClient:
    def __init__(self,origin,principal_id,key_id,secret_provider,*,clock=time.time):
        self.origin=relay_origin(origin);self.principal_id=valid_uuid(principal_id);self.key_id=valid_uuid(key_id)
        self.secret_provider=secret_provider;self.clock=clock
        self.server_time=None;self.elapsed=0

    def request(self,method,path,body=b''):
        if method not in ('GET','POST') or not path.startswith('/relay/v1/') or any(c in path for c in '?\r\n#'):
            raise RelayUnavailable()
        stamp=str(int(self.clock()));nonce=str(uuid.uuid4())
        message='\n'.join(['OHA-RELAY-HTTP-v1',method,path,self.principal_id,self.key_id,stamp,nonce,hashlib.sha256(body).hexdigest()])
        signature=b64(hmac.digest(self.secret_provider(),message.encode(),'sha256'))
        headers={'X-Relay-Principal-Id':self.principal_id,'X-Relay-Key-Id':self.key_id,'X-Relay-Timestamp':stamp,
            'X-Relay-Nonce':nonce,'X-Relay-Signature':signature,'Content-Type':'application/json'}
        try:
            start=time.monotonic()
            status,raw,date=exchange(self.origin+path,method,headers,body)
            self.elapsed=time.monotonic()-start
            self.server_time=parsedate_to_datetime(date).timestamp() if date else None
            if method == 'POST' and path.endswith('/result'):
                if status == 200 and not raw:
                    return None
                raise RelayUnavailable(status)
            if status==204 and not raw:return None
            if status != 200 and (status != 202 or path.endswith('/release')):
                raise RelayUnavailable(status)
            def pairs(items):
                result={}
                for key,value in items:
                    if key in result:raise ValueError()
                    result[key]=value
                return result
            value=json.loads(raw,object_pairs_hook=pairs,parse_constant=lambda _:(_ for _ in ()).throw(ValueError()))
            if not isinstance(value,dict):raise ValueError()
            return value
        except (HTTPUnavailable,OSError,ValueError,TypeError,RecursionError):raise RelayUnavailable() from None



MAILBOX_ADMIN_PATHS = {
    'status': '/relay/v1/admin/status',
    'create_mailbox': '/relay/v1/admin/pairing-mailboxes',
    'read_mailbox': '/relay/v1/admin/pairing-mailboxes/read',
    'complete_mailbox': '/relay/v1/admin/pairing-mailboxes/complete',
}


class RelayAdminClient:
    def __init__(self,warehouse):
        self.warehouse=warehouse

    def request(self,command):
        w=self.warehouse
        cfg=w.config
        action=command['action']
        auxiliary=action in MAILBOX_ADMIN_PATHS
        if auxiliary:
            path=MAILBOX_ADMIN_PATHS[action]
        elif action in ('enroll','revoke'):
            path='/relay/v1/admin/pairings'+('/revoke' if action=='revoke' else '')
        else:
            raise RelayUnavailable()
        key_id=cfg.key_ids['admin']
        w.credential('admin')
        body=canonical(command | {'protocol':RELAY_ADMIN_PROTOCOL,'warehouse_id':cfg.warehouse_id,
                                  'nonce':str(uuid.uuid4()),'issued_at':int(w.clock())})
        sig=w.keys.sign_admin(key_id,RELAY_ADMIN_DOMAIN+body)
        headers={'X-OHA-Admin-Key-Id':key_id,'X-OHA-Admin-Signature':b64(sig),'Content-Type':'application/json'}
        fields=('request_id','device_id','pairing_epoch')
        try:
            if auxiliary:
                status,raw,_=exchange(cfg.relay_origin+path,'POST',headers,body,deadline=3)
                if status!=200:
                    raise RelayUnavailable(status)
                try:
                    return decode_object(raw,4096)
                except ProtocolError:
                    raise RelayUnavailable(status) from None
            status,raw,_=exchange(cfg.relay_origin+path,'POST',headers,body)
            if action=='revoke' and status==404:
                expected=dict(protocol=RELAY_ADMIN_PROTOCOL,error='unknown_epoch',**{field:command[field] for field in fields})
                if decode_object(raw,8192)==expected:
                    raise RelayAdminPairingNotFound(status)
            if status not in (200,201):
                raise RelayUnavailable(status)
            result=decode_object(raw,8192)
            if (set(result)!=set(fields)|{'status'} or any(result[k]!=command[k] for k in fields)
                    or result['status'] not in ('active','revoked')):
                raise ValueError()
            return result
        except (HTTPUnavailable,OSError,ValueError,TypeError):
            raise RelayUnavailable() from None

    def health_status(self):
        try:
            status,_,_=exchange(self.warehouse.config.relay_origin+'/healthz','GET',{},b'',deadline=3)
            return status
        except (HTTPUnavailable,OSError):
            return None


class MacPuller:
    def __init__(self,warehouse,client=None,*,idle_poll_interval=60):
        self.warehouse=warehouse;cfg=warehouse.config
        self.idle_poll_interval=idle_poll_interval
        self.client=client or RelayClient(cfg.relay_origin,cfg.consumer_principal_id,cfg.key_ids['consumer'],lambda:warehouse.credential('consumer'),clock=warehouse.clock)
        self.pending=None;self.committed=False;self.failures=0;self.state='starting'

    def ready(self):
        cfg=self.warehouse.config
        self.warehouse.credential('consumer')
        # All required purposes must be available before claiming new ciphertext.
        for purpose in ('recipient','receipt'):
            self.warehouse.keys.load(purpose,cfg.key_ids[purpose])

    def lease_valid(self):
        elapsed=max(time.monotonic()-self.received_mono,time.time()-self.received_wall)
        return elapsed<self.remaining

    def release_after_failure(self,attempt,reason,state):
        self.state=state
        if not self.pending or self.committed:
            return
        claim,_=self.pending
        self.pending=None
        if reason is None or not attempt.can_release or not self.lease_valid():
            return
        try:
            result=self.client.request('POST','/relay/v1/claims/'+claim['lease_id']+'/release',
                                       canonical({'reason':reason}))
        except (RelayUnavailable,KeyUnavailable,MacConflict,MacConfigError,OSError,driver().Error):
            return  # Auth/storage/transport failures leave lease expiry as the fallback.
        fields=('protocol','envelope_id','envelope_sha256','first_accepted_at','expires_at')
        if (isinstance(result,dict) and set(result)==set(fields)|{'status'}
                and all(type(result[k]) is type(claim[k]) and result[k]==claim[k] for k in fields)
                and result['status']=='quarantined'):
            self.state='quarantined'

    def cycle(self):
        w=self.warehouse
        attempt=IntakeAttempt()
        try:
            self.ready()
            if self.pending is None:
                claim=self.client.request('POST','/relay/v1/claims',b'{"limit":1}')
                if claim is None:
                    self.state='idle'
                    self.failures=0
                    return self.idle_poll_interval
                required={'protocol','envelope_id','envelope_sha256','status','first_accepted_at','expires_at','envelope','lease_id','lease_until'}
                if not isinstance(claim,dict) or set(claim)!=required:raise RelayUnavailable()
                valid_uuid(claim['envelope_id']);valid_uuid(claim['lease_id'])
                if (not isinstance(claim['envelope'],dict) or not isinstance(claim['envelope'].get('header'),dict)
                        or any(type(claim[k]) is not int for k in ('first_accepted_at','expires_at','lease_until'))
                        or claim['expires_at']-claim['first_accepted_at']!=72*3600
                        or not claim['first_accepted_at']<claim['lease_until']<=claim['expires_at']):raise RelayUnavailable()
                raw=canonical(claim['envelope'])
                if (claim['protocol']!='oha-relay-status-v1' or claim['status']!='leased'
                        or claim['envelope']['header'].get('envelope_id')!=claim['envelope_id']
                        or hashlib.sha256(raw).hexdigest()!=claim['envelope_sha256']):raise RelayUnavailable()
                server_time=self.client.server_time
                if server_time is None:raise RelayUnavailable()
                self.remaining=min(120,claim['lease_until']-server_time)-self.client.elapsed-1
                self.received_wall=time.time();self.received_mono=time.monotonic()
                self.pending=(claim,raw);self.committed=False
            claim,raw=self.pending
            if not self.committed:
                w.accept(raw,lease_valid=self.lease_valid,attempt=attempt)
                self.committed=True
            receipt=w.receipt_for(claim['envelope_id'])
            result=self.client.request('POST','/relay/v1/envelopes/'+claim['envelope_id']+'/receipt',
                canonical({'lease_id':claim['lease_id'],'receipt':json.loads(receipt)}))
            if (not isinstance(result,dict) or result.get('status')!='committed'
                    or result.get('envelope_id')!=claim['envelope_id'] or result.get('envelope_sha256')!=claim['envelope_sha256']
                    or result.get('receipt')!=json.loads(receipt)):raise RelayUnavailable()
            w.mark_posted(claim['envelope_id'],receipt_expires_at=result.get('receipt_expires_at'))
            self.pending=None;self.state='stored';self.failures=0
            return 0
        except KeyUnavailable:
            self.release_after_failure(attempt,'key_unavailable','paused_key')
        except PairingPending:
            self.release_after_failure(attempt,'pairing_pending','pairing_pending')
        except LeaseExpired:
            self.pending=None;self.state='lease_retry'
        except (ProtocolError,IngestValidationError,IngestConflictError,MacConflict):
            self.release_after_failure(attempt,'invalid_envelope','local_rejected')
            # A committed batch remains recoverable from its durable receipt
            # material. Local rejection must not monopolize the pull loop.
            self.pending=None
        except RelayUnavailable as error:
            if error.status in (401,404,409,410):self.pending=None
            self.state='network_backoff'
        except (OSError,driver().Error) as error:
            reason='transient_storage' if is_transient_storage_error(error) else None
            self.release_after_failure(attempt,reason,'storage_backoff')
        except (KeyError,TypeError,RecursionError):
            self.pending=None;self.state='network_backoff'
        self.failures+=1
        return min(300,2**min(self.failures,9))
