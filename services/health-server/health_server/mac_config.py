"""Non-secret configuration for the logged-in user's synthetic Mac owner."""
from dataclasses import dataclass
import json
from pathlib import Path
from urllib.parse import urlsplit

from .relay_config import parse_pairing
from .relay_crypto import valid_uuid


class MacConfigError(ValueError):pass


def relay_origin(value):
    try:
        if not isinstance(value,str) or any(c in value for c in '?#\r\n\t'):raise ValueError()
        parsed=urlsplit(value)
        if (parsed.username or parsed.password or parsed.query or parsed.fragment or parsed.path
                or not parsed.hostname or parsed.port==0):raise ValueError()
        # HTTP is allowed only for this explicitly synthetic local loopback gate.
        if parsed.scheme!='https' and not (parsed.scheme=='http' and parsed.hostname in ('127.0.0.1','::1')):
            raise ValueError()
        return value
    except (ValueError,TypeError,AttributeError):raise MacConfigError('invalid pinned relay origin') from None


@dataclass(frozen=True)
class MacConfig:
    root: Path
    warehouse_id: str
    key_ids: dict
    consumer_principal_id: str
    relay_origin: str
    helper: Path
    port: int
    pairings: tuple

    @classmethod
    def from_mapping(cls,value):
        try:
            fields={'profile','synthetic_only','root','warehouse_id','key_ids','consumer_principal_id','relay_origin','helper','port','pairings'}
            if (set(value)!=fields or value['profile']!='relay-mac-synthetic' or value['synthetic_only'] is not True):raise ValueError()
            ids=value['key_ids']
            if set(ids)!={'warehouse','recipient','receipt','consumer','worker'} or len(set(ids.values()))!=5:raise ValueError()
            for key in ids.values():valid_uuid(key)
            valid_uuid(value['warehouse_id']);valid_uuid(value['consumer_principal_id'])
            root=Path(value['root']);helper=Path(value['helper'])
            if not root.is_absolute() or not helper.is_absolute():raise ValueError()
            if any(part.casefold() in ('containers','group containers') for path in (root.resolve(),helper.resolve()) for part in path.parts):raise ValueError()
            if any(part.casefold().endswith('.app') for part in root.resolve().parts):raise ValueError()
            if type(value['port']) is not int or not 1024<=value['port']<=65535:raise ValueError()
            pairings=tuple(parse_pairing(p) for p in value['pairings'])
            if not pairings or len({(p.device_id,p.pairing_epoch) for p in pairings})!=len(pairings):raise ValueError()
            if any(p.warehouse_id!=value['warehouse_id'] or p.recipient_key_id!=ids['recipient'] or p.receipt_key_id!=ids['receipt'] for p in pairings):raise ValueError()
            return cls(root,value['warehouse_id'],dict(ids),value['consumer_principal_id'],relay_origin(value['relay_origin']),helper,value['port'],pairings)
        except (ValueError,TypeError,KeyError,AttributeError):raise MacConfigError('invalid synthetic Mac configuration') from None

    @classmethod
    def read(cls,path):
        return cls.from_mapping(json.loads(Path(path).read_text()))
