"""Explicit relay profiles. No model or plaintext warehouse keys."""
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path

from .relay_crypto import Pairing, canonical, unb64, b64, valid_uuid

RAILWAY_QUEUE_ROOT = Path('/data/queue')
PERSONAL_RESULTS_PROFILE = 'relay-results-personal'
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

    @classmethod
    def from_mapping(cls, value, root):
        try:
            fields={'profile','synthetic_only','warehouse_id','volume_id','pairings','credentials'}
            if (not isinstance(value,dict) or set(value)!=fields
                    or value['profile'] not in ('relay-synthetic', 'relay-results-synthetic', PERSONAL_RESULTS_PROFILE)
                    or value['synthetic_only'] is not (value['profile'] != PERSONAL_RESULTS_PROFILE)):
                raise ValueError()
            warehouse=valid_uuid(value['warehouse_id']);volume=valid_uuid(value['volume_id'])
            if not isinstance(value['pairings'],list) or not value['pairings']:
                raise ValueError()
            pairings=tuple(parse_pairing(p) for p in value['pairings'])
            results_enabled = value['profile'] != 'relay-synthetic'
            if value['profile'] == PERSONAL_RESULTS_PROFILE and (len(pairings) != 1 or not pairings[0].supports_results):
                raise ValueError()
            if any(p.warehouse_id != warehouse or (p.supports_results and not results_enabled) for p in pairings):
                raise ValueError()
            owners={(p.device_id,p.pairing_epoch) for p in pairings}
            if len(owners)!=len(pairings):raise ValueError()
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
                    or {c.role for c in credentials}!={'upload','consumer'}):raise ValueError()
            return cls(Path(root),warehouse,volume,pairings,tuple(credentials),results_enabled,value['synthetic_only'])
        except (ValueError,TypeError,KeyError,AttributeError):
            personal = isinstance(value,dict) and value.get('profile') == PERSONAL_RESULTS_PROFILE
            raise RelayConfigError('invalid personal relay configuration' if personal else 'invalid synthetic relay configuration') from None

    @classmethod
    def from_env(cls):
        try:
            return cls.from_mapping(json.loads(os.environ['OHA_RELAY_CONFIG']),RAILWAY_QUEUE_ROOT)
        except (ValueError,KeyError):
            raise RelayConfigError('explicit relay configuration required') from None
