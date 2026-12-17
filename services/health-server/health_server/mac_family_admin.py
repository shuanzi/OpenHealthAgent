"""Family administration and durable two-sided pairing reconciliation."""

import base64
import hashlib
import hmac
import json
import logging
import os
import re
import threading
import uuid
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from .family_schema import ALLOWED_SAMPLE_METRIC_TYPES, ensure_legacy_revoked_ops, primary_member
from .mac_keys import KeyUnavailable
from .mac_relay import RelayAdminClient, RelayAdminPairingNotFound, RelayUnavailable
from .mac_store import audit, driver, MacConflict
from .mac_schedules import cancel_pending, manual_run, save_schedule
from .mac_webhooks import parse_target, reconcile_webhook_queue, RejectedTarget
from .memory_store import MarkdownMemoryStore, MemoryError, MemoryPathError, MemoryWriteTransaction
from .relay_config import FAMILY_RELAY_PROFILE, pairing_mapping, parse_pairing
from .relay_crypto import ProtocolError, b64, canonical, decode_canonical, unb64, valid_uuid
from .summary import HEALTHKIT_BEHAVIOR_METRICS, SummaryRepository

SLUG=re.compile(r'[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?')
PAIR_PROTOCOL='oha-family-pair-v1'
COMBINED_PROTOCOL='oha-family-pair-v2'
COMBINED_DOMAIN=b'OHA-FAMILY-DEVICE-v2\n'
DEVICE_DOMAIN=b'OHA-FAMILY-DEVICE-v1\n'
DEVICE_FIELDS={'protocol','kind','invite_id','invite_sha256','device_id','pairing_epoch',
               'device_signing_key_id','device_signing_public','proof'}
EVENTS={'daily_sync_updated','sleep_ingested','workout_ingested','morning_outlook_due','evening_review_due',
        'weekly_review_due','morning_sync_reminder_due','evening_sync_reminder_due'}
SCOPES={'read:l1','read:l2','read:l3','records:read','records:write','memory:read','memory:write'}
INSIGHTS_WRITE_ONLY = r'members/[^/]+/(?:preferences|agent-schedule(?:/run)?)|memory/(?:compact|proposals/[^/]+/resolve)|experiments/[^/]+'
INSIGHTS_WRITE_ONLY_PATH = re.compile(r'/local/v2/(?:'+INSIGHTS_WRITE_ONLY+r')')
ADMIN_PATH=re.compile(r'/local/v2/(?:members(?:/[^/]+/delete)?|pairings/(?:enroll|invitations|[^/]+/(?:revoke|retry))|relay/verify'
                      r'|daily/(?:offers|confirm|restrict|revoke|status)|agent-tokens(?:/[^/]+/revoke)?|webhooks(?:/[^/]+/delete)?|experiments|'+INSIGHTS_WRITE_ONLY+r')')
EXPERIMENT_STATUSES = ('active', 'paused', 'completed', 'archived')
EXPERIMENT_COLUMNS = ('experiment_id', 'tag_key', 'title', 'target_metric', 'status',
                      'started_date', 'ended_date', 'created_at', 'updated_at')
EXPERIMENT_TARGETS = ALLOWED_SAMPLE_METRIC_TYPES | {'night_hrv_ms', 'sleep_duration_h', 'sleep_efficiency_pct'}
PREFERENCE_RANGES = {'sleep_target_min': (240, 720), 'max_hr_override': (100, 230), 'age_years': (10, 120),
                     'step_target': (1, 2**63 - 1)}
PREFERENCE_SWITCHES = ('elder_mobility_enabled', 'hide_scores_mode', 'health_age_opt_in')

MAILBOX_PATH=re.compile(r'/local/v2/pairings/mailboxes/([^/]+)')


MAILBOX_PROTOCOL = 'oha-family-pair-mailbox-v1'
ACTIVATION_DOMAIN = b'OHA-FAMILY-ACTIVATE-v1\n'


def mailbox_keys(secret, mailbox_id):
    def derive(info):
        return HKDF(algorithm=hashes.SHA256(), length=32, salt=mailbox_id.encode('ascii'), info=info).derive(secret)
    return derive(b'OHA-MAILBOX-SUBMIT-v1'), derive(b'OHA-MAILBOX-AEAD-v1')


def mailbox_aad(invite, mailbox_id):
    fields = ('expires_at', 'invite_id', 'pairing_epoch', 'warehouse_id')
    return canonical({field: invite[field] for field in fields}
                     | dict(mailbox_id=mailbox_id, protocol=MAILBOX_PROTOCOL))


def open_response(sealed, key, aad, response_sha256):
    raw = unb64(sealed)
    if not 29 <= len(raw) <= 2048:
        raise ValueError()
    plaintext = ChaCha20Poly1305(key).decrypt(raw[:12], raw[12:], aad)
    if hashlib.sha256(plaintext).hexdigest() != response_sha256:
        raise ValueError()
    return plaintext


def activation_message(invite, mailbox_id, response_sha256):
    fields = ('device_id', 'invite_id', 'pairing_epoch', 'warehouse_id')
    return ACTIVATION_DOMAIN + canonical({field: invite[field] for field in fields}
                                         | dict(mailbox_id=mailbox_id, response_sha256=response_sha256))


@dataclass
class MailboxSession:
    invite: dict = field(repr=False)
    key: bytes = field(repr=False)
    aad: bytes = field(repr=False)
    invalid: bool = False
    completion: dict | None = field(default=None,repr=False)
    delivered: bool = False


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


def member_slug(db, member):
    return db.execute('SELECT slug FROM family_members WHERE member_id=?', (member,)).fetchone()[0]


def member_memory_slug(db, member):
    slug = member_slug(db, member)
    if db.execute('SELECT 1 FROM member_deletions WHERE slug=? AND member_id<>?', (slug, member)).fetchone():
        raise MemoryPathError("member slug was previously deleted")
    return slug


def member_today(warehouse):
    return datetime.fromtimestamp(warehouse.clock(), ZoneInfo(warehouse.config.timezone)).date()


def preferences_view(values):
    return {key: values.get(key) for key in PREFERENCE_RANGES} | {
        key: bool(values.get(key)) for key in PREFERENCE_SWITCHES
    }


def local_date(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}', value):
        raise AdminError(400)
    try:
        return date.fromisoformat(value).isoformat()
    except ValueError:
        raise AdminError(400) from None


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
        self.mailboxes={}
        from .mac_daily import MacDailyAdmin
        self.daily = MacDailyAdmin(warehouse)

    def _audit(self,db,action,member=None):
        audit(db,'family.'+action,self.warehouse.clock(),personal=True,member=member)

    def dispatch(self,token,path,body):
        parts=path.split('/')[3:]
        if len(parts) == 2 and parts[0] == 'daily':
            return self.daily.dispatch(token, parts[1], body)
        with self.lock:
            now=int(self.warehouse.clock())
            self._expire_mailboxes(now)
            if parts==['relay','verify'] or parts[:2]==['pairings','mailboxes']:
                with self.warehouse.read_snapshot() as db:
                    self.warehouse.authorize_desktop_admin(db,token)
                fields(body,set())
                if parts==['relay','verify']:
                    return 200,self.verify_relay()
                return 200,self.read_mailbox(valid_uuid(parts[2]))
            inviting=parts==['pairings','invitations']
            if (inviting or (parts==['pairings','enroll'] and 'device_response' not in body)) and 'device_id' in body:
                with self.warehouse.read_snapshot() as db:
                    self.warehouse.authorize_desktop_admin(db,token)
                    fields(body,{'member_id','device_display_name','device_id'},{'daily_scope'})
                    member=resolve_member(db,valid_uuid(body['member_id']))
                    device=valid_uuid(body['device_id'])
                    text(body['device_display_name'])
                    revoked=db.execute("SELECT 1 FROM member_devices WHERE member_id=? AND device_id=? AND status='revoked'",
                                       (member,device)).fetchone()
                if revoked:
                    self._reconcile_ops(member,device=device,action='revoke')
            unused_keys=[]
            with MemoryWriteTransaction() as memory_transaction, self.warehouse.transaction() as db:
                self.warehouse.authorize_desktop_admin(db,token)
                member=body.get('member_id')
                if parts==['members']:
                    result=self.save_member(db,body,now)
                    if result[0]==409:
                        return result
                    member=result[1]['member_id']
                elif parts[0]=='members' and len(parts) in (3,4) and parts[2]=='agent-schedule':
                    member=resolve_member(db,valid_uuid(parts[1]))
                    if len(parts)==4:
                        return 202,manual_run(db,self.warehouse,member,body,now)
                    return 200,save_schedule(db,self.warehouse,member,body,now)
                elif parts[0]=='members' and parts[-1]=='preferences':
                    member=resolve_member(db,parts[1])
                    result=self.save_preferences(db,member,body,now)
                    if body:
                        self._audit(db,'members.preferences',member)
                    return 200,result
                elif parts[0]=='members':
                    fields(body,{'confirm_slug'})
                    member=valid_uuid(parts[1])
                    result=self.stage_delete(db,member,body['confirm_slug'],now)
                elif inviting:
                    fields(body,{'member_id','device_display_name'},{'device_id','daily_scope'})
                    member=resolve_member(db,valid_uuid(member))
                    result=self.create_invite(db,member,body,now,unused_keys)
                elif parts==['pairings','enroll']:
                    result=self.enroll(db,body,now,unused_keys)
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
                elif parts[0]=='memory':
                    member=resolve_member(db,valid_uuid(member) if 'member_id' in body else None)
                    action='memory.compact' if parts[-1]=='compact' else 'memory.proposals.resolve'
                    self._audit(db,action+'.pending',member)
                    audit_row=db.execute('SELECT last_insert_rowid()').fetchone()[0]
                    memory=self.manage_memory(db,member,parts,body,memory_transaction)
                    db.execute('UPDATE audit_log SET action=? WHERE rowid=?', ('family.'+action,audit_row))
                    return 200,memory
                elif parts[0]=='experiments':
                    member=resolve_member(db,valid_uuid(member) if 'member_id' in body else None)
                    if len(parts)==1:
                        result=self.create_experiment(db,member,body,now)
                        self._audit(db,'experiments.create',member)
                        return 201,result
                    result=self.update_experiment(db,member,valid_uuid(parts[1]),body,now)
                    if 'status' in body:
                        self._audit(db,'experiments.update',member)
                    if 'log_correction' in body:
                        self._audit(db,'experiments.correct_log',member)
                    return 200,result
                else:
                    fields(body,set())
                    hook=valid_uuid(parts[1])
                    row=db.execute('SELECT member_id FROM member_webhooks WHERE webhook_id=?',(hook,)).fetchone()
                    if row:
                        member=row[0]
                        cancel_pending(db,member,now,'webhook_unavailable',hook=hook)
                        db.execute('UPDATE member_agent_schedules SET enabled=0,webhook_id=NULL,updated_at=? '
                                   'WHERE member_id=? AND webhook_id=?',(stamp(now),member,hook))
                        db.execute('DELETE FROM member_webhooks WHERE webhook_id=? AND member_id=?',(hook,member))
                    result=204,None
                action=parts[-1] if parts[-1] in ('delete','revoke','retry') else 'write'
                self._audit(db,parts[0]+'.'+action,member)
            # Never delete a signing key until the transaction consuming its invitation commits.
            for key in unused_keys:
                try:
                    self.warehouse.keys.delete('daily_signing',key)
                except (KeyUnavailable,OSError):
                    logging.getLogger(__name__).warning('Could not remove unused daily invitation key')
            if inviting:
                return 201,self.online_invite(result[1]['invite'])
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

    def save_preferences(self, db, member, body, now):
        fields(body, (), (*PREFERENCE_RANGES, *PREFERENCE_SWITCHES))
        repository = SummaryRepository(self.warehouse.db_path, self.warehouse.config.root,
                                       member_id=member, connection=db)
        values = preferences_view(repository.get_member_preferences())
        for key, (minimum, maximum) in PREFERENCE_RANGES.items():
            if key in body:
                value = body[key]
                if value is not None and (type(value) is not int or not minimum <= value <= maximum):
                    raise AdminError(400)
                values[key] = value
        for key in PREFERENCE_SWITCHES:
            values[key] = flags(body,key,values[key])
        if body:
            columns = tuple(values)
            db.execute(f"INSERT INTO member_preferences(member_id,{','.join(columns)},updated_at) "
                       f"VALUES ({','.join('?' for _ in range(len(columns) + 2))}) ON CONFLICT(member_id) DO UPDATE SET "
                       + ','.join(f'{key}=excluded.{key}' for key in (*columns, 'updated_at')),
                       (member, *values.values(), stamp(now)))
            from .mac_daily import mark_dirty
            mark_dirty(db,member,now)
        return values

    def manage_memory(self, db, member, parts, body, transaction):
        store = MarkdownMemoryStore(self.warehouse.config.resolve_memory_root())
        slug = member_memory_slug(db, member)
        today = member_today(self.warehouse)
        if parts[-1]=='compact':
            fields(body, (), ('member_id','expected_etag'))
            if 'expected_etag' in body and not isinstance(body['expected_etag'],str):
                raise AdminError(400)
            return store.compact_member_memory(slug,expected_etag=body.get('expected_etag'),
                                               source='mac-ui',today=today,member_id=member,transaction=transaction)
        fields(body, ('action','expected_etag'), ('member_id','target_section'))
        options = {'target_section':body['target_section']} if 'target_section' in body else {}
        return store.resolve_memory_proposal(slug,entry_id=parts[2],action=body['action'],
                                             expected_etag=body['expected_etag'],source='mac-ui',
                                             today=today,member_id=member,transaction=transaction,**options)

    def create_experiment(self, db, member, body, now):
        fields(body, ('tag_key','title','target_metric'), ('member_id','started_date'))
        tag = body['tag_key']
        if not isinstance(tag,str) or not re.fullmatch(r'[a-z][a-z0-9_-]{0,63}',tag):
            raise AdminError(400)
        title = text(body['title'])
        target = body['target_metric']
        if not isinstance(target,str) or target not in EXPERIMENT_TARGETS:
            raise AdminError(400)
        today = member_today(self.warehouse).isoformat()
        started = local_date(body['started_date']) if 'started_date' in body else today
        if started > today:
            raise AdminError(400)
        if db.execute('SELECT 1 FROM member_experiments WHERE member_id=? AND tag_key=? AND started_date=?',
                      (member,tag,started)).fetchone():
            raise AdminError(409)
        result = dict(experiment_id=uid(),tag_key=tag,title=title,target_metric=target,status='active',
                      started_date=started,ended_date=None,created_at=stamp(now),updated_at=stamp(now))
        db.execute('INSERT INTO member_experiments(member_id,'+','.join(EXPERIMENT_COLUMNS)+') VALUES (?,?,?,?,?,?,?,?,?,?)',
                   (member,*(result[key] for key in EXPERIMENT_COLUMNS)))
        self.sync_experiment_behavior_logs(db, member, tag, stamp(now))
        return self.with_active_experiment_count(db,member,result)

    def sync_experiment_behavior_logs(self, db, member, tag, now, *, observed_date=None):
        if tag in HEALTHKIT_BEHAVIOR_METRICS:
            if observed_date is None:
                today = member_today(self.warehouse)
                start, end = (today - timedelta(days=90)).isoformat(), today.isoformat()
            else:
                start = end = observed_date
            repo = SummaryRepository(self.warehouse.db_path, self.warehouse.config.root, member_id=member, connection=db)
            repo.sync_healthkit_behavior_logs(start, end, now)

    @staticmethod
    def with_active_experiment_count(db, member, result):
        count = db.execute("SELECT COUNT(*) FROM member_experiments WHERE member_id=? AND status='active'", (member,)).fetchone()[0]
        return dict(result,active_experiment_count=count,
                    active_experiment_warning='建议同时聚焦 3–5 项活跃实验。' if count > 5 else None)

    def update_experiment(self, db, member, experiment_id, body, now):
        fields(body, (), ('member_id','status','log_correction'))
        if 'status' not in body and 'log_correction' not in body:
            raise AdminError(400)
        row = db.execute('SELECT '+','.join(EXPERIMENT_COLUMNS)+' FROM member_experiments WHERE member_id=? AND experiment_id=?',
                         (member,experiment_id)).fetchone()
        if row is None:
            raise AdminError(404)
        result = dict(zip(EXPERIMENT_COLUMNS,row))
        when = stamp(now)
        if 'status' in body:
            status = body['status']
            if status not in EXPERIMENT_STATUSES:
                raise AdminError(400)
            ended = (result['ended_date'] or member_today(self.warehouse).isoformat()
                     if status in ('completed','archived') else None)
            db.execute('UPDATE member_experiments SET status=?,ended_date=?,updated_at=? WHERE member_id=? AND experiment_id=?',
                       (status,ended,when,member,experiment_id))
            result.update(status=status,ended_date=ended,updated_at=when)
            if status == 'active':
                self.sync_experiment_behavior_logs(db, member, result['tag_key'], when)
        if 'log_correction' in body:
            correction = body['log_correction']
            if not isinstance(correction,dict):
                raise AdminError(400)
            fields(correction, ('local_date','occurred'), ('value_text',))
            corrected_date = local_date(correction['local_date'])
            occurred = flags(correction,'occurred',False)
            value = correction.get('value_text')
            if value is not None and not isinstance(value,str):
                raise AdminError(400)
            self.sync_experiment_behavior_logs(db, member, result['tag_key'], when, observed_date=corrected_date)
            changed = db.execute("UPDATE member_behavior_logs SET occurred=?,source='mac_correction',updated_at=?"
                                 + (',value_text=?' if 'value_text' in correction else '')
                                 + ' WHERE member_id=? AND tag_key=? AND local_date=?',
                                 [occurred,when] + ([value] if 'value_text' in correction else [])
                                 + [member,result['tag_key'],corrected_date]).rowcount
            if not changed:
                raise AdminError(404)
        return self.with_active_experiment_count(db,member,result)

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
            if db.execute('SELECT 1 FROM member_deletions WHERE slug=?',(slug,)).fetchone():
                return 409,{'error':'conflict'}
            member=uid()
            db.execute("INSERT INTO family_members VALUES (?,?,?,'member',0,?,?)",(member,slug,name,when,when))
            code=201
        return code,members(db,member)[0]

    def enroll(self,db,body,now,unused_keys):
        member=resolve_member(db,valid_uuid(body.get('member_id')))
        if 'device_response' not in body:
            fields(body,{'member_id','device_display_name'},{'device_id','daily_scope'})
            return self.create_invite(db,member,body,now,unused_keys)
        fields(body,{'member_id','device_response','confirmation_code'},{'mailbox_id'})
        response=body['device_response']
        self._response_domain(response)
        invite_id=valid_uuid(response['invite_id'])
        if body.get('mailbox_id') is not None:
            session=self.mailboxes.get(valid_uuid(body['mailbox_id']))
            if session is None:
                raise AdminError(404)
            if session.invite['invite_id']!=invite_id or session.invite['member_id']!=member:
                raise AdminError(409)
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
        pairing,consent=self._verify_response(invite,response,now)
        signing=response['device_signing_key_id']
        self._check_available_device(db,member,device,existing_only=False)
        if consent is not None:
            from .mac_daily import stage_pairing
            stage_pairing(db,consent)
        elif 'daily_offer' in invite:
            unused_keys.append(invite['daily_offer']['daily_signing_key_id'])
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

    @staticmethod
    def _response_domain(response):
        if not isinstance(response,dict) or response.get('kind')!='device_response':
            raise AdminError(400)
        if response.get('protocol')==PAIR_PROTOCOL and set(response)==DEVICE_FIELDS:
            return DEVICE_DOMAIN
        if response.get('protocol')==COMBINED_PROTOCOL and set(response)==DEVICE_FIELDS|{'daily_response'}:
            return COMBINED_DOMAIN
        raise AdminError(400)

    def _verify_response(self,invite,response,now):
        domain=self._response_domain(response)
        if (any(response[k]!=invite[k] for k in ('protocol','device_id','pairing_epoch','invite_id'))
                or response['invite_sha256']!=hashlib.sha256(canonical(invite)).hexdigest()):
            raise AdminError(400)
        signing=valid_uuid(response['device_signing_key_id'])
        public=unb64(response['device_signing_public'],32)
        try:
            ed25519.Ed25519PublicKey.from_public_bytes(public).verify(
                unb64(response['proof'],64),domain+canonical({k:v for k,v in response.items() if k!='proof'}))
        except InvalidSignature:
            raise AdminError(400) from None
        pairing=parse_pairing({k:invite[k] for k in ('warehouse_id','device_id','pairing_epoch','recipient_key_id',
                              'recipient_public','receipt_key_id','receipt_public')}
                              | {'device_signing_key_id':signing,'device_public':response['device_signing_public']})
        consent=None
        if invite['protocol']==COMBINED_PROTOCOL:
            from .mac_daily import pairing_consent
            consent=pairing_consent(invite,response['daily_response'],pairing,now)
        return pairing,consent

    def _expire_mailboxes(self,now):
        for mailbox in [key for key,value in self.mailboxes.items() if value.invite['expires_at']<=now]:
            del self.mailboxes[mailbox]

    def online_invite(self,invite):
        self._expire_mailboxes(int(self.warehouse.clock()))
        offline=dict(invite=invite,mailbox_id=None,qr_payload=canonical(invite).decode())
        if len(self.mailboxes)>=16:
            return offline
        mailbox=uid()
        secret=os.urandom(32)
        token,key=mailbox_keys(secret,mailbox)
        admin=self.warehouse.config.key_ids['admin']
        expires=invite['expires_at']
        try:
            public=self.warehouse.keys.public('admin',admin)
            result=self.client.request(dict(action='create_mailbox',request_id=uid(),mailbox_id=mailbox,
                submit_token_sha256=hashlib.sha256(token).hexdigest(),expires_at=expires))
        except (RelayUnavailable,KeyUnavailable,MacConflict,OSError):
            return offline
        if result!=dict(status='waiting_device',mailbox_id=mailbox,expires_at=expires):
            return offline
        self.mailboxes[mailbox]=MailboxSession(invite,key,mailbox_aad(invite,mailbox))
        envelope=dict(protocol=MAILBOX_PROTOCOL,invite=invite,mailbox=dict(mailbox_id=mailbox,
            mailbox_secret=b64(secret),admin_key_id=admin,admin_public_key=b64(public)))
        return dict(invite=invite,mailbox_id=mailbox,qr_payload=canonical(envelope).decode())

    def read_mailbox(self,mailbox):
        session=self.mailboxes.get(mailbox)
        if session is None:
            raise AdminError(404)
        invite=session.invite
        if session.invalid:
            raise AdminError(409)
        self._deliver_completion(mailbox,session)
        base=dict(mailbox_id=mailbox,expires_at=invite['expires_at'])
        if session.delivered:
            return dict(status='completed',**base)
        try:
            result=self.client.request(dict(action='read_mailbox',request_id=uid(),mailbox_id=mailbox))
        except RelayUnavailable as error:
            raise AdminError(404 if error.status==404 else 503) from None
        try:
            if (set(result)!={'status','mailbox_id','expires_at','response_sha256','sealed_response'}
                    or result['mailbox_id']!=mailbox or result['expires_at']!=invite['expires_at']):
                raise ValueError()
            status=result['status']
            if status=='waiting_device' and result['sealed_response'] is None and result['response_sha256'] is None:
                return dict(status=status,**base)
            if status=='completed' and session.completion is not None and result['sealed_response'] is None:
                if result['response_sha256']!=session.completion['response_sha256']:
                    raise ValueError()
                return dict(status=status,**base)
            if status!='responded':
                raise ValueError()
            raw=open_response(result['sealed_response'],session.key,session.aad,result['response_sha256'])
            response=decode_canonical(raw,2048)
            self._verify_response(invite,response,int(self.warehouse.clock()))
            with self.warehouse.read_snapshot() as db:
                row=db.execute('SELECT response_digest FROM rm3_pairing_invites WHERE invite_id=? AND member_id=?',
                               (invite['invite_id'],invite['member_id'])).fetchone()
                if row is None or (row[0] is not None and row[0]!=result['response_sha256']):
                    raise ValueError()
                if row[0] is None:
                    self._check_available_device(db,invite['member_id'],invite['device_id'],existing_only=False)
            code=f'{int.from_bytes(hashlib.sha256(raw).digest()[:8],"big")%1000000:06d}'
            return dict(status=status,device_response=response,confirmation_code=code,**base)
        except (ValueError,InvalidTag):
            session.invalid=True
            raise AdminError(409) from None

    def _deliver_completion(self,mailbox,session):
        invite=session.invite
        if session.delivered or session.invalid or invite['expires_at']<=self.warehouse.clock():
            return
        member,device,epoch=(invite[field] for field in ('member_id','device_id','pairing_epoch'))
        try:
            with self.warehouse.read_snapshot() as db:
                enrolled=db.execute(
                    "SELECT i.response_digest FROM rm3_pairing_invites i "
                    "JOIN rm3_admin_ops o ON o.request_id=i.request_id AND o.action='enroll' AND o.state='done' "
                    "JOIN member_devices d ON d.member_id=i.member_id AND d.device_id=i.device_id "
                    "AND d.pairing_epoch=i.epoch "
                    "JOIN rm3_pairings p ON p.member_id=i.member_id AND p.device_id=i.device_id AND p.epoch=i.epoch "
                    "WHERE i.invite_id=? AND i.member_id=? AND i.device_id=? AND i.epoch=? "
                    "AND i.response_digest IS NOT NULL AND d.status='active' AND p.revoked=0 AND NOT EXISTS ("
                    "SELECT 1 FROM rm3_admin_ops r WHERE r.member_id=i.member_id AND r.device_id=i.device_id "
                    "AND r.epoch=i.epoch AND r.action='revoke' AND r.state<>'done')",
                    (invite['invite_id'],member,device,epoch),
                ).fetchone()
            if enrolled is None:
                return
            if session.completion is None:
                session.completion=dict(action='complete_mailbox',request_id=uid(),mailbox_id=mailbox,
                    device_id=device,pairing_epoch=epoch,response_sha256=enrolled[0],
                    admin_key_id=self.warehouse.config.key_ids['admin'])
            command=session.completion
            if 'activation_signature' not in command:
                signature=self.warehouse.keys.sign_admin(command['admin_key_id'],
                    activation_message(invite,mailbox,command['response_sha256']))
                command['activation_signature']=b64(signature)
            session.delivered=self.client.request(command)=={'status':'completed'}
        except (RelayUnavailable,KeyUnavailable,MacConflict,OSError,driver().Error):
            pass

    def verify_relay(self):
        try:
            value=self.client.request(dict(action='status',request_id=uid()))
        except RelayUnavailable as error:
            if error.status==404:
                health=self.client.health_status()
                if health is not None:
                    detail=('Relay 可达，当前版本缺少在线配对探测。' if health==200
                            else 'Relay 主机已响应，健康探测未通过。')
                    return dict(reachable=True,authenticated=False,mailbox_supported=False,warehouse_id=None,detail=detail)
            elif error.status is not None:
                return dict(reachable=True,authenticated=False,mailbox_supported=False,warehouse_id=None,
                            detail='Relay 已响应，签名探测未通过。')
            return dict(reachable=False,authenticated=False,mailbox_supported=False,warehouse_id=None,
                        detail='Relay 健康探测失败或连接超时。')
        except (KeyUnavailable,MacConflict,OSError,driver().Error):
            return dict(reachable=self.client.health_status() is not None,authenticated=False,mailbox_supported=False,warehouse_id=None,
                        detail='本机管理密钥暂不可用。')
        expected=dict(status='ok',warehouse_id=self.warehouse.config.warehouse_id,
                      profile=FAMILY_RELAY_PROFILE,mailbox_supported=True)
        if value!=expected or value['mailbox_supported'] is not True:
            return dict(reachable=True,authenticated=False,mailbox_supported=False,warehouse_id=None,
                        detail='Relay 响应的仓库或协议与本机配置不符。')
        return dict(reachable=True,authenticated=True,mailbox_supported=True,warehouse_id=value['warehouse_id'],
                    detail='已验证 Relay 仓库绑定，支持在线配对。')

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

    def create_invite(self,db,member,body,now,unused_keys):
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
        if 'daily_scope' in body:
            from .mac_daily import make_offer,validate_pairing_scope
            validate_pairing_scope(body['daily_scope'])
            offer=make_offer(w,member,device,invite['pairing_epoch'],invite['expires_at'],body['daily_scope'])
            invite.update(protocol=COMBINED_PROTOCOL,daily_offer={k:offer[k] for k in (
                'grant_id','daily_signing_key_id','daily_signing_public','scope')})
        for (raw,) in db.execute('SELECT body FROM rm3_pairing_invites WHERE expires_at<=? '
                                 'AND response_digest IS NULL AND body IS NOT NULL',(now,)):
            expired=json.loads(raw)['invite']
            if 'daily_offer' in expired:
                unused_keys.append(expired['daily_offer']['daily_signing_key_id'])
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
        from .mac_daily import revoke_device
        revoke_device(db,device,epoch,now)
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
                    from .mac_daily import activate_pairing
                    activate_pairing(db,member,device,epoch,int(w.clock()))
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
        if status=='active':
            for mailbox,session in self.mailboxes.items():
                invite=session.invite
                if (invite['member_id'],invite['device_id'],invite['pairing_epoch'])==(member,device,epoch):
                    self._deliver_completion(mailbox,session)
        return (202 if state=='pending' else 200),dict(device_id=device,pairing_epoch=epoch,status=status)

    def _reconcile_ops(self,member=None, *, device=None, epoch=None, action=None):
        self._expire_mailboxes(int(self.warehouse.clock()))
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
        if action in (None,'enroll'):
            # A confirmed response survives a failed first delivery attempt in the invite row.
            for mailbox,session in self.mailboxes.items():
                if all(value is None or session.invite[field]==value
                       for field,value in (('member_id',member),('device_id',device),('pairing_epoch',epoch))):
                    self._deliver_completion(mailbox,session)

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
        cancel_pending(db,member,now,'member_unavailable')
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
            deletion=db.execute('SELECT d.slug FROM member_deletions d JOIN family_members m USING(member_id) '
                                'WHERE d.member_id=?',(member,)).fetchone()
            if deletion is None:
                return 204,None
            if db.execute("SELECT 1 FROM rm3_admin_ops WHERE member_id=? AND (state='pending' OR "
                          "(state='failed' AND action='revoke'))",(member,)).fetchone():
                return 202,{'status':'pending'}
            try:
                store=MarkdownMemoryStore(self.warehouse.config.resolve_memory_root())
                store.archive_deleted_member_files(deletion[0],member)
            except (MemoryError,OSError):
                self._audit(db,'members.memory_archive_failed',member)
                return 202,{'status':'pending'}
            if db.execute("SELECT 1 FROM mac_daily_grants WHERE member_id=? AND state='revoking'",(member,)).fetchone():
                return 202,{'status':'pending'}
            db.execute('DELETE FROM mac_daily_ops WHERE grant_id IN (SELECT grant_id FROM mac_daily_grants WHERE member_id=?)',(member,))
            db.execute('DELETE FROM mac_daily_grants WHERE member_id=?',(member,))
            db.execute('DELETE FROM mac_daily_dirty WHERE member_id=?',(member,))
            if self.warehouse.has_historical_results:
                db.execute('DELETE FROM rm3_result_deliveries WHERE commit_id IN (SELECT commit_id FROM rm3_batches WHERE member_id=?)',(member,))
            for table in ('rm3_jobs','rm3_receipts'):
                db.execute(f'DELETE FROM {table} WHERE commit_id IN (SELECT commit_id FROM rm3_batches WHERE member_id=?)',(member,))
            for table in ('rm3_batches','health_samples','health_sleep_segments','health_workouts','health_sources','ingest_batches',
                          'registered_devices','health_daily_summary','health_weekly_summary','health_baseline',
                          'member_agent_schedule_runs','member_agent_schedules','member_agent_records',
                          'member_agent_tokens','member_webhooks','rm3_pairing_invites','rm3_pairings','member_devices','family_members'):
                db.execute(f'DELETE FROM {table} WHERE member_id=?',(member,))
            self._audit(db,'members.delete_complete',member)
        return 204,None

    def issue_agent_token(self,db,body,now):
        fields(body,{'member_id','label'},{'scopes','allow_l3_samples','allowed_metrics','can_write_records','can_write_memory'})
        member=resolve_member(db,valid_uuid(body['member_id']))
        label=text(body['label'])
        l3=flags(body,'allow_l3_samples',False)
        write=flags(body,'can_write_records',True)
        write_memory=flags(body,'can_write_memory',False)
        allowed=SCOPES-({'read:l3'} if not l3 else set())-({'records:write'} if not write else set())
        if not write_memory:
            allowed=allowed-{'memory:write'}
        scopes=sorted(subset(body['scopes'],allowed)) if 'scopes' in body else sorted(allowed)
        metrics=body.get('allowed_metrics')
        if metrics is not None:
            metrics=subset(metrics,ALLOWED_SAMPLE_METRIC_TYPES)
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
        fields(body,{'member_id','label','target_url','event_types'},{'webhook_id','debounce_sec','enabled','sign','rotate_secret'})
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
        rotate=flags(body,'rotate_secret',False)
        if rotate and not sign:
            raise AdminError(400)
        secret=(b64(os.urandom(32)) if rotate else old_secret or b64(os.urandom(32))) if sign else None
        db.execute('INSERT INTO member_webhooks(webhook_id,member_id,label,target_url,secret_hmac_b64,event_types_json,'
                   'debounce_sec,enabled,created_at) VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(webhook_id) DO UPDATE SET '
                   'label=excluded.label,target_url=excluded.target_url,secret_hmac_b64=excluded.secret_hmac_b64,'
                   'event_types_json=excluded.event_types_json,debounce_sec=excluded.debounce_sec,enabled=excluded.enabled '
                   'WHERE member_webhooks.member_id=excluded.member_id',
                   (hook,member,label,target,secret,json.dumps(sorted(events)),delay,enabled,stamp(now)))
        if existing:
            if not enabled or target!=existing[3] or sign!=bool(old_secret) or rotate:
                reason='webhook_changed' if target!=existing[3] or rotate else 'webhook_unavailable'
                cancel_pending(db,member,now,reason,hook=hook)
                reconcile_webhook_queue(db,member,hook,set())
            elif set(json.loads(existing[4]))-set(events):
                cancel_pending(db,member,now,'webhook_changed',hook=hook)
                reconcile_webhook_queue(db,member,hook,set(events))
        result=dict(webhook_id=hook,enabled=enabled)
        if secret and (not old_secret or rotate):
            result['secret_hmac_b64']=secret
            result['signing_secret']=secret
            result['standard_webhook_secret']='whsec_'+base64.b64encode(unb64(secret,32)).decode('ascii')
        return (200 if existing else 201),result
