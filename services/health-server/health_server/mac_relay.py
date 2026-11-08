"""Pinned outbound relay client and the trusted owner's sequential pull loop."""
import hashlib
import hmac
import json
import time
from email.utils import parsedate_to_datetime
import uuid

from .ingest import IngestValidationError,IngestConflictError
from .mac_config import relay_origin
from .mac_keys import KeyUnavailable
from .mac_store import MacConflict,driver,LeaseExpired
from .mac_http import exchange,HTTPUnavailable
from .relay_crypto import b64,canonical,valid_uuid,ProtocolError


class RelayUnavailable(Exception):
    def __init__(self,status=None):
        super().__init__('relay operation unavailable');self.status=status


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
            if status==204 and not raw:return None
            if status not in (200,202):raise RelayUnavailable(status)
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



class MacPuller:
    def __init__(self,warehouse,client=None):
        self.warehouse=warehouse;cfg=warehouse.config
        self.client=client or RelayClient(cfg.relay_origin,cfg.consumer_principal_id,cfg.key_ids['consumer'],lambda:warehouse.credential('consumer'))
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

    def cycle(self):
        w=self.warehouse
        try:
            self.ready()
            if self.pending is None:
                claim=self.client.request('POST','/relay/v1/claims',b'{"limit":1}')
                if claim is None:self.state='idle';self.failures=0;return 60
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
                w.accept(raw,lease_valid=self.lease_valid)
                self.committed=True
            receipt=w.receipt_for(claim['envelope_id'])
            result=self.client.request('POST','/relay/v1/envelopes/'+claim['envelope_id']+'/receipt',
                canonical({'lease_id':claim['lease_id'],'receipt':json.loads(receipt)}))
            if (not isinstance(result,dict) or result.get('status')!='committed'
                    or result.get('envelope_id')!=claim['envelope_id'] or result.get('envelope_sha256')!=claim['envelope_sha256']
                    or result.get('receipt')!=json.loads(receipt)):raise RelayUnavailable()
            w.mark_posted(claim['envelope_id'])
            self.pending=None;self.state='stored';self.failures=0
            return 0
        except KeyUnavailable:
            if not self.committed:self.pending=None
            self.state='paused_key'
        except LeaseExpired:
            self.pending=None;self.state='lease_retry'
        except (ProtocolError,IngestValidationError,IngestConflictError,MacConflict):
            if self.pending:
                try:self.client.request('POST','/relay/v1/claims/'+self.pending[0]['lease_id']+'/release',canonical({'reason':'invalid_envelope'}))
                except (RelayUnavailable,KeyUnavailable,MacConflict):pass
                self.pending=None
            self.state='quarantined'
        except RelayUnavailable as error:
            if error.status in (401,404,409,410):self.pending=None
            self.state='network_backoff'
        except (OSError,driver().Error):
            if not self.committed:self.pending=None
            self.state='storage_backoff'
        except (KeyError,TypeError,RecursionError):
            self.pending=None;self.state='network_backoff'
        self.failures+=1
        return min(300,2**min(self.failures,9))
