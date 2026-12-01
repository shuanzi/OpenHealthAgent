"""Family administration and durable two-sided pairing reconciliation."""

import hashlib
import hmac
import json
import os
import re
import threading
import uuid
from datetime import datetime, timezone

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519

from .family_schema import ensure_legacy_revoked_ops, primary_member
from .mac_keys import KeyUnavailable
from .mac_relay import RelayAdminClient, RelayAdminPairingNotFound, RelayUnavailable
from .mac_store import audit, driver, MacConflict
from .mac_webhooks import parse_target, reconcile_webhook_queue, RejectedTarget
from .relay_config import pairing_mapping, parse_pairing
from .relay_crypto import b64, canonical, unb64, valid_uuid

SLUG=re.compile(r'[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?')
PAIR_PROTOCOL='oha-family-pair-v1'
DEVICE_DOMAIN=b'OHA-FAMILY-DEVICE-v1\n'
DEVICE_FIELDS={'protocol','kind','invite_id','invite_sha256','device_id','pairing_epoch',
               'device_signing_key_id','device_signing_public','proof'}
EVENTS={'daily_sync_updated','sleep_ingested','workout_ingested'}
SCOPES={'read:l1','read:l2','read:l3','records:read','records:write'}
ADMIN_PATH=re.compile(r'/local/v2/(?:members(?:/[^/]+/delete)?|pairings/(?:enroll|[^/]+/(?:revoke|retry))'
                      r'|agent-tokens(?:/[^/]+/revoke)?|webhooks(?:/[^/]+/delete)?)')


class AdminError(ValueError):
    def __init__(self,status):
        super().__init__('family request rejected')
        self.status=status


def uid():
    return str(uuid.uuid4())


def stamp(timestamp):
    return datetime.fromtimestamp(timestamp,timezone.utc).isoformat().replace('+00:00','Z')


def text(value,maximum=80):
    if not isinstance(value,str) or not 1<=len(value.strip())<=maximum or any(ord(c)<32 for c in value):
        raise AdminError(400)
    return value.strip()


def flags(body,name,default):
    value=body.get(name,default)
    if type(value) is not bool:
        raise AdminError(400)
    return value


def subset(value,allowed):
    if (not isinstance(value,list) or any(not isinstance(v,str) or v not in allowed for v in value)
            or len(set(value))!=len(value)):
        raise AdminError(400)
    return value


def fields(body,required,optional=()):
    if not set(required)<=set(body)<=set(required)|set(optional):
        raise AdminError(400)


def resolve_member(db,member=None):
    if member is None:
        return primary_member(db)
    valid_uuid(member)
    row=db.execute('SELECT 1 FROM family_members m WHERE member_id=? AND NOT EXISTS '
                   '(SELECT 1 FROM member_deletions d WHERE d.member_id=m.member_id)',(member,)).fetchone()
    if row is None:
        raise AdminError(404)
    return member


def members(db,member=None):
    where=' WHERE m.member_id=?' if member else ''
    rows=db.execute(
        "SELECT m.member_id,m.slug,m.display_name,m.role,m.is_primary,"
        "(SELECT count(*) FROM member_devices d WHERE d.member_id=m.member_id AND d.status='active'),"
        "(SELECT max(committed_at) FROM rm3_batches b WHERE b.member_id=m.member_id),"
        "(SELECT count(*) FROM member_agent_tokens t WHERE t.member_id=m.member_id AND t.revoked_at IS NULL),"
        "CASE WHEN EXISTS(SELECT 1 FROM member_webhooks h WHERE h.member_id=m.member_id "
        "AND h.enabled=1 AND h.last_triggered_at IS NOT NULL AND "
        "(h.last_status_code IS NULL OR h.last_status_code NOT BETWEEN 200 AND 299)) THEN 'delivery_failed' "
        "WHEN EXISTS(SELECT 1 FROM member_webhooks h WHERE h.member_id=m.member_id AND h.enabled=1) "
        "THEN 'enabled' ELSE 'disabled' END,d.member_id IS NOT NULL FROM family_members m "
        "LEFT JOIN member_deletions d ON d.member_id=m.member_id"+where+' ORDER BY m.is_primary DESC,m.slug',
        (member,) if member else (),
    )
    return [dict(member_id=member_id,slug=slug,display_name=name,role=role,is_primary=bool(primary),
                 device_count=0 if deleting else devices,last_ingested_at=stamp(last) if not deleting and last is not None else None,
                 agent_token_count=0 if deleting else tokens,webhook_status='disabled' if deleting else webhook,
                 deleting=bool(deleting))
            for member_id,slug,name,role,primary,devices,last,tokens,webhook,deleting in rows]


def webhook_target(value, config):
    try:
        return parse_target(config, value).url
    except RejectedTarget:
        raise AdminError(400) from None


def member_details(db, member):
    result = members(db, member)[0]
    result['devices'] = [
        dict(device_id=device, display_name=name, pairing_epoch=epoch,
             status='sync_failed' if state=='failed' else f'pending_{action}' if state=='pending' else status,
             pending_action=action,
             created_at=created, revoked_at=revoked)
        for device, name, epoch, status, created, revoked, action, state in db.execute(
            'SELECT d.device_id,d.display_name,d.pairing_epoch,d.status,d.created_at,d.revoked_at,o.action,o.state '
            'FROM member_devices d LEFT JOIN rm3_admin_ops o ON o.request_id=COALESCE(('
            'SELECT request_id FROM rm3_admin_ops WHERE member_id=d.member_id AND device_id=d.device_id '
            "AND epoch=d.pairing_epoch AND state<>'done' ORDER BY rowid DESC LIMIT 1), ("
            'SELECT request_id FROM rm3_admin_ops WHERE member_id=d.member_id AND device_id=d.device_id '
            "AND d.status='revoked' AND action='revoke' AND state<>'done' "
            "ORDER BY (state='failed') DESC,rowid DESC LIMIT 1)) "
            'WHERE d.member_id=? ORDER BY d.created_at,d.device_id', (member,))
    ]
    result['agent_tokens'] = [
        dict(token_id=token_id, label=label, scopes=json.loads(scopes), allow_l3_samples=bool(l3),
             allowed_metrics=json.loads(metrics) if metrics is not None else None, can_write_records=bool(write),
             created_at=created, last_used_at=used)
        for token_id, label, scopes, l3, metrics, write, created, used in db.execute(
            'SELECT token_id,label,scopes_json,allow_l3_samples,allowed_metrics_json,can_write_records,created_at,last_used_at '
            'FROM member_agent_tokens WHERE member_id=? AND revoked_at IS NULL ORDER BY created_at,token_id', (member,))
    ]
    result['webhooks'] = [
        dict(webhook_id=hook, label=label, target_url=url, event_types=json.loads(events), debounce_sec=delay,
             enabled=bool(enabled), signed=bool(signed), last_triggered_at=triggered, last_status_code=code, created_at=created)
        for hook, label, url, events, delay, enabled, signed, triggered, code, created in db.execute(
            'SELECT webhook_id,label,target_url,event_types_json,debounce_sec,enabled,secret_hmac_b64 IS NOT NULL,'
            'last_triggered_at,last_status_code,created_at FROM member_webhooks WHERE member_id=? '
            'ORDER BY created_at,webhook_id', (member,))
    ]
    return result


class MacFamilyAdmin:
    def __init__(self,warehouse,client=None):
        self.warehouse=warehouse
        self.client=client or RelayAdminClient(warehouse)
        self.lock=threading.Lock()

    def _audit(self,db,action,member=None):
        audit(db,'family.'+action,self.warehouse.clock(),personal=True,member=member)

    def dispatch(self,token,path,body):
        parts=path.split('/')[3:]
        now=int(self.warehouse.clock())
        with self.lock:
            if parts==['pairings','enroll'] and 'device_response' not in body and 'device_id' in body:
                with self.warehouse.read_snapshot() as db:
                    self.warehouse.authorize_desktop_admin(db,token)
                    fields(body,{'member_id','device_display_name','device_id'})
                    member=resolve_member(db,valid_uuid(body['member_id']))
                    device=valid_uuid(body['device_id'])
                    text(body['device_display_name'])
                    revoked=db.execute("SELECT 1 FROM member_devices WHERE member_id=? AND device_id=? AND status='revoked'",
                                       (member,device)).fetchone()
                if revoked:
                    self._reconcile_ops(member,device=device,action='revoke')
            with self.warehouse.transaction() as db:
                self.warehouse.authorize_desktop_admin(db,token)
                member=body.get('member_id')
                if parts==['members']:
                    result=self.save_member(db,body,now)
                    member=result[1]['member_id']
                elif parts[0]=='members':
                    fields(body,{'confirm_slug'})
                    member=valid_uuid(parts[1])
                    result=self.stage_delete(db,member,body['confirm_slug'],now)
                elif parts==['pairings','enroll']:
                    result=self.enroll(db,body,now)
                elif parts[0]=='pairings':
                    fields(body,{'pairing_epoch'})
                    device,epoch=valid_uuid(parts[1]),valid_uuid(body['pairing_epoch'])
                    member=self.pairing_owner(db,device,epoch)
                    if parts[2]=='retry':
                        current_revoked=self._current_revoked(db,member,device,epoch)
                        result=self.stage_retry(db,device,epoch,member,current_revoked=current_revoked)
                    else:
                        result=self.stage_revoke(db,device,epoch,now)
                elif parts==['agent-tokens']:
                    result=self.issue_agent_token(db,body,now)
                elif parts[0]=='agent-tokens':
                    fields(body,set())
                    resource=valid_uuid(parts[1])
                    member=self.revoke_token(db,resource,now)
                    result=204,None
                elif parts==['webhooks']:
                    result=self.save_webhook(db,body,now)
                else:
                    fields(body,set())
                    hook=valid_uuid(parts[1])
                    row=db.execute('SELECT member_id FROM member_webhooks WHERE webhook_id=?',(hook,)).fetchone()
                    if row:
                        member=row[0]
                        db.execute('DELETE FROM member_webhooks WHERE webhook_id=? AND member_id=?',(hook,member))
                    result=204,None
                action=parts[-1] if parts[-1] in ('delete','revoke','retry') else 'write'
                self._audit(db,parts[0]+'.'+action,member)
            if result[0]!=202:
                return result
            if parts[0]=='members':
                self._reconcile_ops(parts[1])
                return self.finish_delete(parts[1])
            request=result[1]
            if parts[-1]=='retry':
                self._reconcile_ops(member,device=device,epoch=None if current_revoked else epoch)
                return self.operation_result(request, retry=True)
            if parts[-1]=='revoke':
                self._reconcile_ops(member,device=device,action='revoke')
            else:
                self._settle(request)
            return self.operation_result(request)

    def save_member(self,db,body,now):
        name=text(body.get('display_name'))
        when=stamp(now)
        if 'member_id' in body:
            fields(body,{'member_id','display_name'})
            member=resolve_member(db,valid_uuid(body['member_id']))
            db.execute('UPDATE family_members SET display_name=?,updated_at=? WHERE member_id=?',(name,when,member))
            code=200
        else:
            fields(body,{'slug','display_name'})
            slug=body['slug']
            if not isinstance(slug,str) or not SLUG.fullmatch(slug):
                raise AdminError(400)
            if db.execute('SELECT 1 FROM family_members WHERE slug=?',(slug,)).fetchone():
                raise AdminError(409)
            member=uid()
            db.execute("INSERT INTO family_members VALUES (?,?,?,'member',0,?,?)",(member,slug,name,when,when))
            code=201
        return code,members(db,member)[0]

    def enroll(self,db,body,now):
        member=resolve_member(db,valid_uuid(body.get('member_id')))
        if 'device_response' not in body:
            fields(body,{'member_id','device_display_name'},{'device_id'})
            return self.create_invite(db,member,body,now)
        fields(body,{'member_id','device_response','confirmation_code'})
        response=body['device_response']
        if not isinstance(response,dict) or set(response)!=DEVICE_FIELDS:
            raise AdminError(400)
        if response['protocol']!=PAIR_PROTOCOL or response['kind']!='device_response':
            raise AdminError(400)
        invite_id=valid_uuid(response['invite_id'])
        row=db.execute('SELECT device_id,epoch,expires_at,body,response_digest,request_id FROM rm3_pairing_invites '
                       'WHERE invite_id=? AND member_id=?',(invite_id,member)).fetchone()
        if row is None:
            raise AdminError(404)
        device, epoch, expires, raw, previous, request=row
        encoded=canonical(response)
        digest=hashlib.sha256(encoded).digest()
        expected=f'{int.from_bytes(digest[:8],"big")%1000000:06d}'
        code=body['confirmation_code']
        if (not isinstance(code,str) or not re.fullmatch('[0-9]{6}',code) or not hmac.compare_digest(code,expected)
                or response['device_id']!=device or response['pairing_epoch']!=epoch):
            raise AdminError(400)
        if previous is not None:
            if previous!=digest.hex():
                raise AdminError(409)
            return 202,request
        if expires<=now or raw is None:
            raise AdminError(409)
        stored=json.loads(raw);invite=stored['invite']
        if response['invite_sha256']!=hashlib.sha256(canonical(invite)).hexdigest():
            raise AdminError(400)
        signing=valid_uuid(response['device_signing_key_id'])
        public=unb64(response['device_signing_public'],32)
        try:
            ed25519.Ed25519PublicKey.from_public_bytes(public).verify(
                unb64(response['proof'],64),DEVICE_DOMAIN+canonical({k:v for k,v in response.items() if k!='proof'}))
        except InvalidSignature:
            raise AdminError(400) from None
        self._check_available_device(db,member,device,existing_only=False)
        pairing=parse_pairing({k:invite[k] for k in ('warehouse_id','device_id','pairing_epoch','recipient_key_id',
                              'recipient_public','receipt_key_id','receipt_public')}
                              | {'device_signing_key_id':signing,'device_public':response['device_signing_public']})
        db.execute('INSERT INTO rm3_pairings(member_id,device_id,epoch,body,revoked) VALUES (?,?,?,?,1)',
                   (member,device,epoch,canonical(pairing_mapping(pairing))))
        db.execute("INSERT INTO member_devices VALUES (?,?,?,?,'revoked',?,?) "
                   "ON CONFLICT(device_id) DO UPDATE SET display_name=excluded.display_name,pairing_epoch=excluded.pairing_epoch "
                   "WHERE member_devices.member_id=excluded.member_id",
                   (device,member,stored['name'],epoch,stamp(now),stamp(now)))
        request=uid()
        command={k:invite[k] for k in ('device_id','pairing_epoch','upload_principal_id','upload_key_id','upload_secret')}
        command.update(action='enroll',request_id=request,device_signing_key_id=signing,
                       device_signing_public=response['device_signing_public'])
        self._stage(db,member,command)
        db.execute('UPDATE rm3_pairing_invites SET body=NULL,response_digest=?,request_id=? WHERE invite_id=? AND member_id=?',
                   (digest.hex(),request,invite_id,member))
        return 202,request

    def _check_available_device(self,db,member,device,*,existing_only):
        old=db.execute('SELECT member_id,status FROM member_devices WHERE device_id=?',(device,)).fetchone()
        if old is None:
            if existing_only or db.execute('SELECT 1 FROM rm3_admin_ops WHERE device_id=?',(device,)).fetchone():
                raise AdminError(409)
        elif old!=(member,'revoked') or db.execute(
            "SELECT 1 FROM rm3_admin_ops WHERE member_id=? AND device_id=? AND state<>'done'",(member,device),
        ).fetchone():
            raise AdminError(409)
        elif db.execute(
            "SELECT 1 FROM rm3_pairings p WHERE member_id=? AND device_id=? AND NOT EXISTS "
            "(SELECT 1 FROM rm3_admin_ops o WHERE o.member_id=p.member_id AND o.device_id=p.device_id "
            "AND o.epoch=p.epoch AND o.action='revoke' AND state='done')",(member,device),
        ).fetchone():
            raise AdminError(409)

    def create_invite(self,db,member,body,now):
        name=text(body['device_display_name'])
        device=valid_uuid(body['device_id']) if 'device_id' in body else uid()
        self._check_available_device(db,member,device,existing_only='device_id' in body)
        w=self.warehouse
        cfg=w.config
        invite=dict(protocol=PAIR_PROTOCOL,kind='invite',invite_id=uid(),expires_at=now+600,
                    relay_origin=cfg.relay_origin,warehouse_id=cfg.warehouse_id,member_id=member,
                    pairing_epoch=uid(),device_id=device,upload_principal_id=uid(),upload_key_id=uid(),upload_secret=b64(os.urandom(32)))
        for purpose in ('recipient','receipt'):
            key_id=cfg.key_ids[purpose]
            invite[purpose+'_key_id']=key_id
            invite[purpose+'_public']=b64(w.keys.public(purpose,key_id))
        db.execute('UPDATE rm3_pairing_invites SET body=NULL WHERE expires_at<=? AND response_digest IS NULL',(now,))
        db.execute('INSERT INTO rm3_pairing_invites(invite_id,member_id,device_id,epoch,expires_at,body) VALUES (?,?,?,?,?,?)',
                   (invite['invite_id'],member,device,invite['pairing_epoch'],now+600,canonical({'invite':invite,'name':name})))
        return 201,{'invite':invite}

    def _stage(self,db,member,command):
        db.execute("INSERT INTO rm3_admin_ops VALUES (?,?,?,?,?,?,'pending')",
                   (command['request_id'],member,command['device_id'],command['pairing_epoch'],command['action'],canonical(command)))

    @staticmethod
    def _cancel_enroll(db,member,device,epoch):
        db.execute("UPDATE rm3_admin_ops SET state='done',command=NULL WHERE member_id=? "
                   "AND device_id=? AND epoch=? AND action='enroll' AND state IN ('pending','failed')",
                   (member,device,epoch))

    def stage_revoke(self,db,device,epoch,now):
        row=db.execute('SELECT member_id FROM rm3_pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
        if row is None:
            old=db.execute("SELECT state FROM rm3_admin_ops WHERE device_id=? AND epoch=? AND action='revoke'",(device,epoch)).fetchone()
            if old and old[0]=='done':
                return 200,dict(device_id=device,pairing_epoch=epoch,status='revoked')
            raise AdminError(404)
        member=row[0]
        db.execute('UPDATE rm3_pairings SET revoked=1 WHERE member_id=? AND device_id=? AND epoch=?',(member,device,epoch))
        db.execute("UPDATE member_devices SET status='revoked',revoked_at=COALESCE(revoked_at,?) "
                   'WHERE member_id=? AND device_id=? AND pairing_epoch=?',(stamp(now),member,device,epoch))
        self._cancel_enroll(db,member,device,epoch)
        ensure_legacy_revoked_ops(db,member=member,device=device)
        request,state=db.execute(
            "SELECT request_id,state FROM rm3_admin_ops WHERE member_id=? AND device_id=? AND epoch=? AND action='revoke'",
            (member,device,epoch),
        ).fetchone()
        if state=='failed':
            request=self._retry_revoke(db,request,device,epoch)
        return 202,request

    @staticmethod
    def _current_revoked(db,member,device,epoch):
        return db.execute(
            "SELECT 1 FROM member_devices WHERE member_id=? AND device_id=? AND pairing_epoch=? AND status='revoked'",
            (member,device,epoch),
        ).fetchone() is not None

    @staticmethod
    def _retry_revoke(db,request,device,epoch):
        # Failed revokes may have been recorded by Relay. Pending commands
        # keep their ID until that first outcome is known.
        new_request=uid()
        command=canonical(dict(action='revoke',request_id=new_request,device_id=device,pairing_epoch=epoch))
        db.execute("UPDATE rm3_admin_ops SET request_id=?,state='pending',command=? WHERE request_id=?",
                   (new_request,command,request))
        return new_request

    def stage_retry(self,db,device,epoch,member,*,current_revoked):
        if member is None:
            raise AdminError(404)
        row=db.execute(
            "SELECT request_id,action,command,state FROM rm3_admin_ops WHERE member_id=? AND device_id=? AND epoch=? "
            "ORDER BY (state<>'done') DESC,rowid DESC LIMIT 1",(member,device,epoch),
        ).fetchone()
        if row is None:
            raise AdminError(404)
        request,action,command,state=row
        if state=='failed':
            if action=='revoke':
                request=self._retry_revoke(db,request,device,epoch)
            elif command is not None:
                db.execute("UPDATE rm3_admin_ops SET state='pending' WHERE request_id=?",(request,))
        if current_revoked:
            failed=db.execute(
                "SELECT request_id,epoch FROM rm3_admin_ops WHERE member_id=? AND device_id=? AND epoch<>? "
                "AND action='revoke' AND state='failed'",(member,device,epoch),
            ).fetchall()
            for historical_request,historical_epoch in failed:
                self._retry_revoke(db,historical_request,device,historical_epoch)
        return 202,request

    @staticmethod
    def pairing_owner(db,device,epoch):
        row=db.execute('SELECT member_id FROM rm3_pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
        if row is None:
            row=db.execute("SELECT member_id FROM rm3_admin_ops WHERE device_id=? AND epoch=? AND action='revoke'",
                           (device,epoch)).fetchone()
        return row[0] if row else None

    def revoke_device(self,device,epoch):
        with self.lock:
            with self.warehouse.transaction() as db:
                device,epoch=valid_uuid(device),valid_uuid(epoch)
                member=self.pairing_owner(db,device,epoch)
                code,value=self.stage_revoke(db,device,epoch,int(self.warehouse.clock()))
                self._audit(db,'pairings.revoke',member)
            if code==202:
                self._reconcile_ops(member,device=device,action='revoke')
                return self.operation_result(value)
            return code,value

    def _settle(self,request):
        w=self.warehouse
        with w.transaction() as db:
            row=db.execute('SELECT member_id,device_id,epoch,action,command,state FROM rm3_admin_ops WHERE request_id=?',(request,)).fetchone()
            if row is None or row[5]!='pending' or row[4] is None:
                return
            member,device,epoch,action,raw,_=row
            if action=='revoke':
                self._cancel_enroll(db,member,device,epoch)
            elif db.execute("SELECT 1 FROM rm3_admin_ops WHERE device_id=? AND epoch=? AND action='revoke'",
                            (device,epoch)).fetchone():
                # Older builds could stage a revoke behind a pending enroll.
                self._cancel_enroll(db,member,device,epoch)
                return
        try:
            status=self.client.request(json.loads(raw))['status']
        except RelayAdminPairingNotFound:
            status='revoked' if action=='revoke' else 'failed'
        except RelayUnavailable as error:
            # A revoke 404 without a matching protocol response leaves the
            # operation pending, so cleanup waits for a verified Relay result.
            if action=='revoke' and error.status==404:
                return
            if error.status not in (400,401,403,404,409,410):
                return
            status='failed'
        if action=='revoke' and status!='revoked':
            status='failed'
        with w.transaction() as db:
            if action=='enroll' and status=='active':
                revoke=db.execute("SELECT 1 FROM rm3_admin_ops WHERE device_id=? AND epoch=? AND action='revoke'",(device,epoch)).fetchone()
                if not revoke:
                    current=db.execute('SELECT display_name FROM member_devices WHERE member_id=? AND device_id=? AND pairing_epoch=?',
                                       (member,device,epoch)).fetchone()
                    if current is None:
                        raise AdminError(409)
                    db.execute('UPDATE rm3_pairings SET revoked=0 WHERE member_id=? AND device_id=? AND epoch=?',(member,device,epoch))
                    db.execute("UPDATE member_devices SET status='active',revoked_at=NULL WHERE member_id=? AND device_id=? AND pairing_epoch=?",
                               (member,device,epoch))
                    db.execute("INSERT INTO registered_devices(member_id,device_id,display_name,secret_ref,status,created_at) "
                               "VALUES (?,?,?,'relay-public','active',?) ON CONFLICT(member_id,device_id) DO UPDATE SET "
                               "display_name=excluded.display_name,status='active'",(member,device,current[0],stamp(w.clock())))
            if action=='revoke' and status=='revoked':
                db.execute("UPDATE registered_devices SET status='revoked' WHERE member_id=? AND device_id=? AND EXISTS "
                           '(SELECT 1 FROM member_devices d WHERE d.device_id=? AND d.member_id=? AND d.pairing_epoch=?)',
                           (member,device,device,member,epoch))
            db.execute("UPDATE rm3_admin_ops SET state=?,command=? WHERE request_id=? AND state='pending'",
                       ('failed' if status=='failed' else 'done',raw if status=='failed' else None,request))
            self._audit(db,'pairings.'+action+'.'+status,member)

    def operation_result(self,request, *, retry=False):
        with self.warehouse.read_snapshot() as db:
            member,device,epoch,action,state=db.execute(
                'SELECT member_id,device_id,epoch,action,state FROM rm3_admin_ops WHERE request_id=?',(request,),
            ).fetchone()
            if action=='revoke' and state=='done' and self._current_revoked(db,member,device,epoch):
                outstanding=db.execute(
                    "SELECT state FROM rm3_admin_ops WHERE member_id=? AND device_id=? AND action='revoke' AND state<>'done' "
                    "ORDER BY (state='failed') DESC LIMIT 1",(member,device),
                ).fetchone()
                if outstanding:
                    state=outstanding[0] if retry else 'pending'
            if state=='failed':
                if retry:
                    return 202,dict(device_id=device,pairing_epoch=epoch,status='sync_failed')
                raise AdminError(409)
            active=db.execute("SELECT 1 FROM member_devices WHERE member_id=? AND device_id=? AND pairing_epoch=? AND status='active'",
                              (member,device,epoch)).fetchone()
        status='pending' if state=='pending' else ('active' if action=='enroll' and active else 'revoked')
        return (202 if state=='pending' else 200),dict(device_id=device,pairing_epoch=epoch,status=status)

    def _reconcile_ops(self,member=None, *, device=None, epoch=None, action=None):
        with self.warehouse.read_snapshot() as db:
            query="SELECT request_id FROM rm3_admin_ops WHERE state='pending'"
            params=()
            for column,value in (('member_id',member),('device_id',device),('epoch',epoch),('action',action)):
                if value is not None:
                    query+=f' AND {column}=?'
                    params+=(value,)
            rows=db.execute(query+' ORDER BY action, rowid',params).fetchall()
        for (request,) in rows:
            self._settle(request)

    def cycle(self):
        with self.lock:
            try:
                self._reconcile_ops()
                with self.warehouse.read_snapshot() as db:
                    deleting=db.execute('SELECT d.member_id FROM member_deletions d JOIN family_members m USING(member_id)').fetchall()
                for (member,) in deleting:
                    self.finish_delete(member)
            except (KeyUnavailable,OSError,driver().Error,MacConflict):
                return 30
        return 30

    def stage_delete(self,db,member,slug,now):
        found=db.execute('SELECT slug,is_primary FROM family_members WHERE member_id=?',(member,)).fetchone()
        if found is None:
            previous=db.execute('SELECT slug FROM member_deletions WHERE member_id=?',(member,)).fetchone()
            if previous is None:
                raise AdminError(404)
            if slug!=previous[0]:
                raise AdminError(409)
            return 204,None
        if found[1] or slug!=found[0]:
            raise AdminError(409)
        db.execute('INSERT OR IGNORE INTO member_deletions VALUES (?,?)',(member,slug))
        db.execute('UPDATE member_agent_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE member_id=?',(stamp(now),member))
        db.execute('UPDATE member_webhooks SET enabled=0 WHERE member_id=?',(member,))
        db.execute('DELETE FROM member_webhook_outbox WHERE member_id=?',(member,))
        db.execute('DELETE FROM member_webhook_deliveries WHERE member_id=?',(member,))
        for device,epoch in db.execute(
            "SELECT device_id,epoch FROM rm3_pairings p WHERE member_id=? AND (revoked=0 OR EXISTS "
            "(SELECT 1 FROM rm3_admin_ops o WHERE o.device_id=p.device_id AND o.epoch=p.epoch "
            "AND o.state<>'done'))",(member,),
        ).fetchall():
            self.stage_revoke(db,device,epoch,now)
        ensure_legacy_revoked_ops(db,member=member)
        return 202,None

    def finish_delete(self,member):
        with self.warehouse.transaction() as db:
            if db.execute("SELECT 1 FROM rm3_admin_ops WHERE member_id=? AND (state='pending' OR "
                          "(state='failed' AND action='revoke'))",(member,)).fetchone():
                return 202,{'status':'pending'}
            if self.warehouse.has_historical_results:
                db.execute('DELETE FROM rm3_result_deliveries WHERE commit_id IN (SELECT commit_id FROM rm3_batches WHERE member_id=?)',(member,))
            for table in ('rm3_jobs','rm3_receipts'):
                db.execute(f'DELETE FROM {table} WHERE commit_id IN (SELECT commit_id FROM rm3_batches WHERE member_id=?)',(member,))
            for table in ('rm3_batches','health_samples','health_sleep_segments','health_workouts','health_sources','ingest_batches',
                          'registered_devices','health_daily_summary','health_weekly_summary','health_baseline','member_agent_records',
                          'member_agent_tokens','member_webhooks','rm3_pairing_invites','rm3_pairings','member_devices','family_members'):
                db.execute(f'DELETE FROM {table} WHERE member_id=?',(member,))
            self._audit(db,'members.delete_complete',member)
        return 204,None

    def issue_agent_token(self,db,body,now):
        from .mac_desktop_read import METRIC_MAP
        fields(body,{'member_id','label'},{'scopes','allow_l3_samples','allowed_metrics','can_write_records'})
        member=resolve_member(db,valid_uuid(body['member_id']))
        label=text(body['label'])
        l3=flags(body,'allow_l3_samples',False)
        write=flags(body,'can_write_records',True)
        allowed=SCOPES-({'read:l3'} if not l3 else set())-({'records:write'} if not write else set())
        scopes=sorted(subset(body['scopes'],allowed)) if 'scopes' in body else sorted(allowed)
        metrics=body.get('allowed_metrics')
        if metrics is not None:
            metrics=subset(metrics,METRIC_MAP)
        token=os.urandom(32)
        token_id=uid()
        db.execute('INSERT INTO member_agent_tokens(token_id,member_id,label,token_sha256,scopes_json,allow_l3_samples,'
                   'allowed_metrics_json,can_write_records,created_at) VALUES (?,?,?,?,?,?,?,?,?)',
                   (token_id,member,label,hashlib.sha256(token).hexdigest(),json.dumps(scopes),l3,
                    json.dumps(metrics) if metrics is not None else None,write,stamp(now)))
        origin=self.warehouse.config.agent_origin
        return 201,dict(token_id=token_id,token=b64(token),
                        mcp_config={'http':{'url':origin+'/agent/v1/mcp','headers':{'Authorization':'Bearer ${OPENHEALTH_AGENT_TOKEN}'}},
                                    'stdio':{'command':'openhealth-cli','args':['mcp','--stdio'],
                                             'env':{'OPENHEALTH_ORIGIN':origin,'OPENHEALTH_AGENT_TOKEN':'${OPENHEALTH_AGENT_TOKEN}'}}},
                        cli_config={'origin':origin,'token_env':'OPENHEALTH_AGENT_TOKEN'})

    def revoke_token(self,db,token_id,now):
        row=db.execute('SELECT member_id FROM member_agent_tokens WHERE token_id=?',(token_id,)).fetchone()
        if row:
            db.execute('UPDATE member_agent_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE token_id=? AND member_id=?',
                       (stamp(now),token_id,row[0]))
        return row[0] if row else None

    def save_webhook(self,db,body,now):
        fields(body,{'member_id','label','target_url','event_types'},{'webhook_id','debounce_sec','enabled','sign'})
        member=resolve_member(db,valid_uuid(body['member_id']))
        label=text(body['label'])
        target=webhook_target(body['target_url'],self.warehouse.config)
        events=subset(body['event_types'],EVENTS)
        delay=body.get('debounce_sec',60)
        if not events or type(delay) is not int or not 1<=delay<=3600:
            raise AdminError(400)
        hook=valid_uuid(body['webhook_id']) if 'webhook_id' in body else uid()
        existing=db.execute('SELECT member_id,secret_hmac_b64,enabled,target_url,event_types_json '
                            'FROM member_webhooks WHERE webhook_id=?',(hook,)).fetchone()
        if 'webhook_id' in body and existing is None:
            raise AdminError(404)
        if existing and existing[0]!=member:
            raise AdminError(409)
        enabled=flags(body,'enabled',bool(existing[2]) if existing else True)
        old_secret=existing[1] if existing else None
        sign=flags(body,'sign',bool(old_secret))
        secret=(old_secret or b64(os.urandom(32))) if sign else None
        db.execute('INSERT INTO member_webhooks(webhook_id,member_id,label,target_url,secret_hmac_b64,event_types_json,'
                   'debounce_sec,enabled,created_at) VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(webhook_id) DO UPDATE SET '
                   'label=excluded.label,target_url=excluded.target_url,secret_hmac_b64=excluded.secret_hmac_b64,'
                   'event_types_json=excluded.event_types_json,debounce_sec=excluded.debounce_sec,enabled=excluded.enabled '
                   'WHERE member_webhooks.member_id=excluded.member_id',
                   (hook,member,label,target,secret,json.dumps(sorted(events)),delay,enabled,stamp(now)))
        if existing:
            if not enabled or target!=existing[3] or sign!=bool(old_secret):
                reconcile_webhook_queue(db,member,hook,set())
            elif set(json.loads(existing[4]))-set(events):
                reconcile_webhook_queue(db,member,hook,set(events))
        result=dict(webhook_id=hook,enabled=enabled)
        if secret and not old_secret:
            result['secret_hmac_b64']=secret
        return (200 if existing else 201),result
