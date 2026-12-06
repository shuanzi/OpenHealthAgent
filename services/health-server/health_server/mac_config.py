"""Non-secret configuration for the logged-in user's Mac owner."""
from __future__ import annotations
from dataclasses import dataclass,field,replace
import ipaddress
import json
import os
import re
import ssl
from pathlib import Path
from urllib.parse import urlsplit
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from .relay_config import parse_pairing, sync_only_mapping
from .relay_crypto import valid_uuid


RESULTS_PROFILE = 'relay-mac-results-synthetic'
PERSONAL_RESULTS_PROFILE = 'relay-mac-results-personal'
FAMILY_PERSONAL_PROFILE = 'relay-mac-family-personal'
BASE_KEY_PURPOSES = {'warehouse', 'recipient', 'receipt', 'consumer', 'worker'}
LOOPBACK_IPS = ('127.0.0.1', '::1')


class MacConfigError(ValueError):pass


def relay_origin(value):
    try:
        if not isinstance(value,str) or any(c.isspace() or ord(c)<32 or c in ('?','#',chr(92)) for c in value):
            raise ValueError()
        parsed=urlsplit(value)
        if (parsed.username or parsed.password or parsed.query or parsed.fragment or parsed.path
                or not parsed.hostname or parsed.port==0):raise ValueError()
        # HTTP is confined to the local loopback gate.
        if parsed.scheme!='https' and not (parsed.scheme=='http' and parsed.hostname in ('127.0.0.1','::1')):
            raise ValueError()
        return value
    except (ValueError,TypeError,AttributeError):raise MacConfigError('invalid pinned relay origin') from None


def local_timezone():
    candidates = (os.environ.get('TZ'), str(Path('/etc/localtime').resolve()).partition('/zoneinfo/')[2])
    for name in candidates:
        if name and not name.startswith('/'):
            try:
                ZoneInfo(name)
                return name
            except (ValueError, ZoneInfoNotFoundError):
                pass
    return 'Asia/Shanghai'


def host_name(value):
    """Canonical IP or ASCII DNS host, without a port or wildcard."""
    if not isinstance(value, str) or '%' in value:
        raise ValueError()
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        if len(value) > 253 or not all(re.fullmatch(r'[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?', part)
                                      for part in value.rstrip('.').split('.')) or value.endswith('..'):
            raise ValueError() from None
        return value.lower().removesuffix('.')


def host_authority(value):
    match = re.fullmatch(r'(\[[0-9a-fA-F:.]+\]|[^:/?#@\[\]\\]+)(?::([0-9]{1,5}))?', value)
    if not match or (match[2] is not None and not 1 <= int(match[2]) <= 65535):
        raise ValueError()
    host = host_name(match[1].strip('[]'))
    if match[1].startswith('[') and ':' not in host:
        raise ValueError()
    return host, int(match[2]) if match[2] else None


def http_origin(value):
    if not isinstance(value, str) or any(c.isspace() or ord(c) < 32 or c in '?#' for c in value):
        raise ValueError()
    url = urlsplit(value)
    if url.scheme not in ('http', 'https') or url.path:
        raise ValueError()
    host_authority(url.netloc)
    return value


def setting_list(value, convert):
    if not isinstance(value, (list, tuple)):
        raise ValueError()
    result = tuple(convert(item) for item in value)
    if len(set(result)) != len(result):
        raise ValueError()
    return result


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
    synthetic_only: bool = True
    signing_profile_paths: dict = field(default_factory=dict)

    key_provider: str = 'native'
    key_directory: Path | None = None
    keychain_broker: bool = False
    timezone: str = field(default_factory=local_timezone)
    agent_listen_host: str = '127.0.0.1'
    agent_port: int | None = None
    agent_allowed_hosts: tuple[str, ...] = ('127.0.0.1', 'localhost', '::1')
    agent_allowed_origin: str | None = None
    webhook_allowed_origins: tuple[str, ...] = ()
    agent_tls_certfile: str | None = None
    agent_tls_keyfile: str | None = None
    agent_public_origin: str | None = None
    memory_root: str | None = None

    def __post_init__(self):
        tls = self.agent_tls_certfile is not None or self.agent_tls_keyfile is not None
        try:
            if tls:
                for path in (self.agent_tls_certfile, self.agent_tls_keyfile):
                    if not isinstance(path, str) or not Path(path).is_absolute() or not Path(path).is_file():
                        raise ValueError()
                ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(
                    self.agent_tls_certfile, self.agent_tls_keyfile, password='')
            elif self.agent_listen_host not in LOOPBACK_IPS:
                raise ValueError()
            if self.agent_separate and self.agent_effective_port == self.port:
                if self.agent_listen_host in ('127.0.0.1', 'localhost', '0.0.0.0'):
                    raise ValueError()
            if self.agent_public_origin is not None:
                origin = urlsplit(http_origin(self.agent_public_origin))
                if origin.scheme == 'http' and origin.hostname not in (*LOOPBACK_IPS, 'localhost'):
                    raise ValueError()
        except (OSError, ValueError):
            raise MacConfigError('invalid Agent TLS or public origin configuration') from None

    @property
    def agent_separate(self):
        return (self.agent_port is not None or self.agent_listen_host != '127.0.0.1'
                or self.agent_tls_certfile is not None)

    @property
    def agent_effective_port(self):
        return self.agent_port if self.agent_port is not None else self.port

    @property
    def agent_origin(self):
        if self.agent_public_origin is not None:
            return self.agent_public_origin
        host = self.agent_listen_host
        if host in ('0.0.0.0', '::'):
            host = next((name for name in self.agent_allowed_hosts
                         if name not in ('127.0.0.1', 'localhost', '::1')), '127.0.0.1' if host == '0.0.0.0' else '::1')
        scheme = 'https' if self.agent_tls_certfile is not None else 'http'
        return f"{scheme}://{f'[{host}]' if ':' in host else host}:{self.agent_effective_port}"


    @property
    def family(self):
        return 'admin' in self.key_ids

    def resolve_memory_root(self) -> Path:
        if self.memory_root is None:
            from .memory_store import DEFAULT_MEMORY_ROOT

            return DEFAULT_MEMORY_ROOT.expanduser()
        return Path(self.memory_root).expanduser().resolve()

    @property
    def results_enabled(self):
        return 'result_signing' in self.key_ids

    @classmethod
    def from_mapping(cls,value):
        try:
            fields={'profile','synthetic_only','root','warehouse_id','key_ids','consumer_principal_id','relay_origin','helper','port','pairings'}
            provider=value.get('key_provider','native')
            if provider=='file':
                fields.discard('helper')
                fields.add('key_directory')
            profile=value['profile']
            family=profile==FAMILY_PERSONAL_PROFILE
            family_defaults = dict(timezone=local_timezone(), agent_listen_host='127.0.0.1', agent_port=None,
                                   agent_allowed_hosts=('127.0.0.1', 'localhost', '::1'), agent_allowed_origin=None,
                                   webhook_allowed_origins=(), agent_tls_certfile=None, agent_tls_keyfile=None,
                                   agent_public_origin=None, memory_root=None)
            optional={'signing_profile_paths','key_provider','keychain_broker'} | family_defaults.keys()
            memory_root = None
            if family:
                memory_root = value.get('memory_root')
                if memory_root is not None and (
                    not isinstance(memory_root, str) or not memory_root.strip() or '\x00' in memory_root
                ):
                    raise ValueError()
            if not family and any(value.get(key, default) != default for key, default in family_defaults.items()):
                # Existing callers can copy vars(config) into a new legacy profile.
                raise ValueError()
            if provider=='native' and value.get('key_directory') is None:
                optional.add('key_directory')
            if (set(value)-optional!=fields
                    or profile not in ('relay-mac-synthetic',RESULTS_PROFILE,PERSONAL_RESULTS_PROFILE,FAMILY_PERSONAL_PROFILE)
                    or value['synthetic_only'] is not (profile not in (PERSONAL_RESULTS_PROFILE,FAMILY_PERSONAL_PROFILE))
                    or provider not in ('native','file') or (provider=='file' and not family)):
                raise ValueError()
            results=profile in (RESULTS_PROFILE,PERSONAL_RESULTS_PROFILE)
            ids=value['key_ids']
            expected = (BASE_KEY_PURPOSES-{'worker'}|{'admin'}) if family else BASE_KEY_PURPOSES|({'result_signing'} if results else set())
            if set(ids) != expected or len(set(ids.values())) != len(expected):raise ValueError()
            for key in ids.values():valid_uuid(key)
            valid_uuid(value['warehouse_id']);valid_uuid(value['consumer_principal_id'])
            root=Path(value['root']);helper=Path(value.get('helper','/'))
            directory=Path(value['key_directory']) if provider=='file' else None
            broker=value.get('keychain_broker',family)
            if type(broker) is not bool or (directory is not None and
                    (not directory.is_absolute() or directory.resolve().is_relative_to(root.resolve()))):
                raise ValueError()
            if not root.is_absolute() or not helper.is_absolute():raise ValueError()
            if any(part.casefold() in ('containers','group containers') for path in (root.resolve(),helper.resolve()) for part in path.parts):raise ValueError()
            if any(part.casefold().endswith('.app') for part in root.resolve().parts):raise ValueError()
            if type(value['port']) is not int or not 1024<=value['port']<=65535:raise ValueError()
            pairings=tuple(parse_pairing(p) for p in value['pairings'])
            if ((not family and not pairings) or (family and not isinstance(value['pairings'],list))
                    or len({(p.device_id,p.pairing_epoch) for p in pairings})!=len(pairings)):
                raise ValueError()
            if any(p.warehouse_id!=value['warehouse_id'] or p.recipient_key_id!=ids['recipient'] or p.receipt_key_id!=ids['receipt'] for p in pairings):raise ValueError()
            if results:
                if len(pairings) != 1 or pairings[0].result_signing_key_id != ids['result_signing']:
                    raise ValueError()
            elif any(p.result_signing_key_id is not None for p in pairings):
                raise ValueError()
            profiles=value.get('signing_profile_paths',{})
            if not isinstance(profiles,dict) or set(profiles)-{'mac','ios'}:raise ValueError()
            if any(not isinstance(p,str) or not Path(p).is_absolute() for p in profiles.values()):raise ValueError()
            origin=relay_origin(value['relay_origin'])
            if family and not origin.startswith('https://'):
                raise ValueError()
            zone = value.get('timezone', family_defaults['timezone'])
            if not isinstance(zone, str):
                raise ValueError()
            if family:
                ZoneInfo(zone)
            listen = host_name(value.get('agent_listen_host', '127.0.0.1'))
            agent_port = value.get('agent_port')
            if agent_port is not None and (type(agent_port) is not int or not 1024 <= agent_port <= 65535):
                raise ValueError()
            hosts = setting_list(value.get('agent_allowed_hosts', family_defaults['agent_allowed_hosts']), host_name)
            if not hosts:
                raise ValueError()
            allowed_origin = value.get('agent_allowed_origin')
            if allowed_origin is not None:
                http_origin(allowed_origin)
            webhook_origins = setting_list(value.get('webhook_allowed_origins', ()), http_origin)
            return cls(root,value['warehouse_id'],dict(ids),value['consumer_principal_id'],origin,helper,
                       value['port'],pairings,value['synthetic_only'],dict(profiles),provider,directory,broker,
                       zone,listen,agent_port,hosts,allowed_origin,webhook_origins,
                       value.get('agent_tls_certfile'),value.get('agent_tls_keyfile'),value.get('agent_public_origin'),
                       memory_root=memory_root)
        except MacConfigError:
            raise
        except (ValueError,TypeError,KeyError,AttributeError,ZoneInfoNotFoundError):
            personal = isinstance(value,dict) and value.get('profile') == PERSONAL_RESULTS_PROFILE
            raise MacConfigError('invalid personal Mac configuration' if personal else 'invalid synthetic Mac configuration') from None

    @classmethod
    def read(cls,path):
        config=cls.from_mapping(json.loads(Path(path).read_text()))
        base=Path(path).resolve().parent/'signing-profiles'
        defaults={name:str(base/(name+'.mobileprovision')) for name in ('mac','ios')}
        return replace(config,signing_profile_paths=defaults|config.signing_profile_paths)

    @classmethod
    def for_family_upgrade(cls,value):
        if value['profile']==FAMILY_PERSONAL_PROFILE:
            return cls.from_mapping(value)
        if value['profile']!=PERSONAL_RESULTS_PROFILE:
            raise MacConfigError('personal Mac configuration required')
        ids=dict(value['key_ids'])
        admin=ids.pop('admin',None)
        if 'admin' in value['key_ids'] and valid_uuid(admin) in ids.values():
            raise MacConfigError('admin key ID conflicts with existing keys')
        return cls.from_mapping(value|{'key_ids':ids})

    def family_upgrade_mapping(self,value,admin):
        if self.family:
            return value
        key_ids={purpose:self.key_ids[purpose] for purpose in BASE_KEY_PURPOSES-{'worker'}}
        return value|dict(profile=FAMILY_PERSONAL_PROFILE,key_ids=key_ids|{'admin':admin},
                          pairings=[sync_only_mapping(pairing) for pairing in self.pairings])
