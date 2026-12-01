"""Explicit relay profiles. No model or plaintext warehouse keys."""
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path

from .relay_crypto import Pairing, canonical, unb64, b64, valid_uuid, validate_signing_public

RAILWAY_QUEUE_ROOT = Path('/data/queue')
PERSONAL_RESULTS_PROFILE = 'relay-results-personal'
FAMILY_RELAY_PROFILE = 'relay-family-personal'
WAREHOUSE_PUBLIC_FIELDS = {'recipient_key_id','recipient_public','receipt_key_id','receipt_public'}
RESULT_PAIRING_FIELDS = {'result_recipient_key_id', 'result_recipient_public',
                         'result_signing_key_id', 'result_signing_public'}


class RelayConfigError(ValueError):
    pass


@dataclass(frozen=True)
class Credential:
    principal_id: str
    key_id: str
    role: str
    warehouse_id: str
    secret: bytes = field(repr=False)
    device_id: str | None = None
    pairing_epoch: str | None = None

    @property
    def binding(self):
        return dict(principal_id=self.principal_id,key_id=self.key_id,role=self.role,
                    warehouse_id=self.warehouse_id,device_id=self.device_id,pairing_epoch=self.pairing_epoch,
                    secret_digest=hashlib.sha256(self.secret).hexdigest())


def pairing_mapping(pairing):
    return {name:(b64(value) if isinstance(value,bytes) else value)
            for name,value in vars(pairing).items() if name != 'revoked' and value is not None}


def sync_only_mapping(pairing):
    return {k:v for k,v in pairing_mapping(pairing).items() if k not in RESULT_PAIRING_FIELDS}


def parse_pairing(value):
    fields={'warehouse_id','device_id','pairing_epoch','recipient_key_id','device_signing_key_id',
            'receipt_key_id','recipient_public','device_public','receipt_public'}
    if (not isinstance(value,dict) or set(value) not in (fields, fields | RESULT_PAIRING_FIELDS)
            or any(value[k] is None for k in set(value) & RESULT_PAIRING_FIELDS)):
        raise RelayConfigError('invalid relay pairing')
    p=Pairing(**{k:unb64(v,32) if k.endswith('_public') else v for k,v in value.items()})
    p.validate()
    return p


@dataclass(frozen=True)
class RelayConfig:
    root: Path
    warehouse_id: str
    volume_id: str
    pairings: tuple[Pairing,...]
    credentials: tuple[Credential,...] = field(repr=False)
    results_enabled: bool = False
    synthetic_only: bool = True
    admin_key_id: str | None = None
    admin_public_key: bytes | None = None
    warehouse_public: dict = field(default_factory=dict)

    @property
    def family(self):
        return not self.synthetic_only and self.admin_key_id is not None

    @property
    def version(self):
        if self.admin_key_id:
            return 4
        return 3 if not self.synthetic_only else (2 if self.results_enabled else 1)

    @classmethod
    def from_mapping(cls, value, root):
        try:
            fields={'profile','synthetic_only','warehouse_id','volume_id','pairings','credentials'}
            admin_fields={'admin_key_id','admin_public_key'}
            optional=set(value)-fields
            profile=value['profile']
            family=profile==FAMILY_RELAY_PROFILE
            admin=admin_fields<=optional
            if (not fields<=set(value) or optional not in (set(),admin_fields,admin_fields|WAREHOUSE_PUBLIC_FIELDS)
                    or profile not in ('relay-synthetic','relay-results-synthetic',PERSONAL_RESULTS_PROFILE,FAMILY_RELAY_PROFILE)
                    or value['synthetic_only'] is not (profile not in (PERSONAL_RESULTS_PROFILE,FAMILY_RELAY_PROFILE))
                    or (family and not admin) or (admin and profile not in (FAMILY_RELAY_PROFILE,'relay-synthetic'))):
                raise ValueError()
            warehouse=valid_uuid(value['warehouse_id']);volume=valid_uuid(value['volume_id'])
            if not isinstance(value['pairings'],list) or (not admin and not value['pairings']):
                raise ValueError()
            pairings=tuple(parse_pairing(p) for p in value['pairings'])
            results_enabled = profile in (PERSONAL_RESULTS_PROFILE,'relay-results-synthetic')
            if value['profile'] == PERSONAL_RESULTS_PROFILE and (len(pairings) != 1 or not pairings[0].supports_results):
                raise ValueError()
            if any(p.warehouse_id != warehouse or (p.supports_results and not results_enabled) for p in pairings):
                raise ValueError()
            owners={(p.device_id,p.pairing_epoch) for p in pairings}
            if len(owners)!=len(pairings) or (admin and len({p.device_id for p in pairings})!=len(pairings)):
                raise ValueError()
            credentials=[]
            if not isinstance(value['credentials'],list) or not value['credentials']:raise ValueError()
            for item in value['credentials']:
                fields={'principal_id','key_id','role','warehouse_id','secret'}
                if item.get('role')=='upload':fields|={'device_id','pairing_epoch'}
                if set(item)!=fields or item['role'] not in ('upload','consumer'):raise ValueError()
                if item['warehouse_id']!=warehouse:raise ValueError()
                for k in fields-{'role','secret'}:valid_uuid(item[k])
                if item['role']=='upload' and (item['device_id'],item['pairing_epoch']) not in owners:raise ValueError()
                credentials.append(Credential(**(item|{'secret':unb64(item['secret'],32)})))
            if (len({(c.principal_id,c.key_id) for c in credentials})!=len(credentials)
                    or len({c.secret for c in credentials})!=len(credentials)
                    or 'consumer' not in {c.role for c in credentials}
                    or (not admin and 'upload' not in {c.role for c in credentials})):raise ValueError()
            admin_id=valid_uuid(value['admin_key_id']) if admin else None
            admin_public=unb64(value['admin_public_key'],32) if admin else None
            public={}
            if admin:
                validate_signing_public(admin_public)
                if WAREHOUSE_PUBLIC_FIELDS<=optional:
                    public={k:(unb64(value[k],32) if k.endswith('_public') else valid_uuid(value[k]))
                            for k in WAREHOUSE_PUBLIC_FIELDS}
                elif pairings:
                    public={k:getattr(pairings[0],k) for k in WAREHOUSE_PUBLIC_FIELDS}
                if not public or any(any(getattr(p,k)!=v for k,v in public.items()) for p in pairings):
                    raise ValueError()
                validate_signing_public(public['receipt_public'])
                if len({admin_id,public['receipt_key_id'],public['recipient_key_id']})!=3:
                    raise ValueError()
                if public['recipient_public']==bytes(32) or admin_public==public['receipt_public']:
                    raise ValueError()
            return cls(Path(root),warehouse,volume,pairings,tuple(credentials),results_enabled,
                       value['synthetic_only'],admin_id,admin_public,public)
        except (ValueError,TypeError,KeyError,AttributeError):
            personal = isinstance(value,dict) and value.get('profile') == PERSONAL_RESULTS_PROFILE
            raise RelayConfigError('invalid personal relay configuration' if personal else 'invalid synthetic relay configuration') from None

    @classmethod
    def from_env(cls):
        try:
            return cls.from_mapping(json.loads(os.environ['OHA_RELAY_CONFIG']),RAILWAY_QUEUE_ROOT)
        except (ValueError,KeyError):
            raise RelayConfigError('explicit relay configuration required') from None
