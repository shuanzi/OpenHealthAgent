"""Native signed Data Protection Keychain bridge. Never cache secret values."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from .relay_crypto import b64,unb64,valid_uuid


class KeyUnavailable(Exception):
    def __init__(self,status=None):
        super().__init__('local protected key unavailable')
        self.status=status


class NativeKeys:
    def __init__(self,helper,warehouse_id,*,scope='rm3synthetic'):
        valid_uuid(warehouse_id)
        if scope not in ('rm3synthetic','personal'):raise KeyUnavailable()
        self.scope=scope
        self.helper=Path(helper);self.warehouse_id=warehouse_id
        if sys.platform!='darwin' or not self.helper.is_absolute() or not self.helper.is_file() or self.helper.is_symlink():
            raise KeyUnavailable()
        if self.helper.stat().st_uid!=os.getuid() or self.helper.stat().st_mode & 0o022:
            raise KeyUnavailable()
        app=self.helper.parent.parent.parent
        if app.suffix!='.app':raise KeyUnavailable()
        verified=subprocess.run(['codesign','--verify','--strict',str(app)],capture_output=True,timeout=15)
        if verified.returncode:raise KeyUnavailable()

    def _call(self,action,purpose,key_id,**fields):
        valid_uuid(key_id)
        if purpose not in ('warehouse','recipient','receipt','consumer','worker','result_signing'):raise KeyUnavailable()
        mode='synthetic' if self.scope=='rm3synthetic' else 'personal'
        request=dict(action=action,warehouse_id=self.warehouse_id,key_id=key_id,purpose=purpose,**fields)
        request[mode]=True
        try:
            result=subprocess.run([str(self.helper),'--'+mode+'-keychain-bridge'],input=json.dumps(request).encode(),
                capture_output=True,timeout=10,env={})
            if result.returncode:
                match=re.fullmatch(rb'keychain unavailable status=(-?\d+)\n',result.stderr)
                raise KeyUnavailable(int(match[1]) if match else None)
            if result.stderr or len(result.stdout)>4096:raise KeyUnavailable()
            def unique(items):
                obj={}
                for name,value in items:
                    if name in obj:raise ValueError()
                    obj[name]=value
                return obj
            value=json.loads(result.stdout,object_pairs_hook=unique)
            if not isinstance(value,dict):raise KeyUnavailable()
            return value
        except (OSError,subprocess.TimeoutExpired,ValueError):raise KeyUnavailable() from None

    def load(self,purpose,key_id):
        try:
            value=self._call('load',purpose,key_id)
            if set(value)!={'key'}:raise ValueError()
            return unb64(value['key'],32)
        except (ValueError,KeyError,TypeError):raise KeyUnavailable() from None

    def create(self,purpose,key_id):
        value=self._call('create',purpose,key_id)
        if set(value)!={'created'} or value['created'] is not True:raise KeyUnavailable()

    def delete(self,purpose,key_id):
        value=self._call('delete',purpose,key_id)
        if set(value)!={'deleted'} or value['deleted'] is not True:raise KeyUnavailable()

    def public(self,purpose,key_id):
        try:
            value=self._call('public',purpose,key_id)
            if set(value)!={'public'}:raise ValueError()
            return unb64(value['public'],32)
        except (ValueError,KeyError,TypeError):raise KeyUnavailable() from None

    def sign_result(self,key_id,payload):
        if not isinstance(payload,bytes) or not 0 < len(payload) <= 8192:
            raise KeyUnavailable()
        try:
            reply = self._call('sign','result_signing',key_id,payload=b64(payload))
            if set(reply) != {'signature'}:
                raise ValueError()
            return unb64(reply['signature'],64)
        except (ValueError,KeyError,TypeError):
            raise KeyUnavailable() from None
