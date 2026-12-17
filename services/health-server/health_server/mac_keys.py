"""Native signed Data Protection Keychain bridge. Never cache secret values."""
from contextlib import contextmanager, nullcontext
import fcntl
import json
import os
from pathlib import Path
import re
import select
import stat
import subprocess
import sys
import threading
import time
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from .relay_crypto import b64,unb64,valid_uuid


ITEM_NOT_FOUND = -25300  # errSecItemNotFound


class KeyUnavailable(Exception):
    def __init__(self,status=None):
        super().__init__('local protected key unavailable')
        self.status=status

    @property
    def missing(self):
        return self.status == ITEM_NOT_FOUND


PURPOSES = {'warehouse', 'recipient', 'receipt', 'consumer', 'worker', 'result_signing', 'daily_signing', 'admin'}
STATUS = re.compile(rb'keychain unavailable status=(-?\d+)\n')


def unique_fields(items):
    result = {}
    for name, value in items:
        if name in result:
            raise ValueError()
        result[name] = value
    return result


class NativeKeys:
    def __init__(self,helper,warehouse_id,*,scope='rm3synthetic',broker=False):
        valid_uuid(warehouse_id)
        if scope not in ('rm3synthetic','personal'):raise KeyUnavailable()
        self.scope=scope
        self.broker=broker
        self._process=None
        self._lock=threading.Lock()
        self.helper=Path(helper);self.warehouse_id=warehouse_id
        if sys.platform!='darwin' or not self.helper.is_absolute() or not self.helper.is_file() or self.helper.is_symlink():
            raise KeyUnavailable()
        if self.helper.stat().st_uid!=os.getuid() or self.helper.stat().st_mode & 0o022:
            raise KeyUnavailable()
        app=self.helper.parent.parent.parent
        if app.suffix!='.app':raise KeyUnavailable()
        try:
            verified=subprocess.run(['codesign','--verify','--strict',str(app)],capture_output=True,timeout=15)
        except (OSError,subprocess.TimeoutExpired):
            raise KeyUnavailable() from None
        if verified.returncode:
            raise KeyUnavailable()

    def _close(self):
        process, self._process = getattr(self,'_process',None), None
        if process is not None:
            process.stdin.close()
            process.stdout.close()
            if process.poll() is None:
                process.kill()
            process.wait()

    def close(self):
        with self._lock:
            self._close()

    def _exchange(self, mode, request):
        if not getattr(self,'broker',False):
            reply=subprocess.run([str(self.helper),'--'+mode+'-keychain-bridge'],
                input=request,capture_output=True,timeout=10,env={})
            if reply.returncode:
                match=STATUS.fullmatch(reply.stderr)
                raise KeyUnavailable(int(match[1]) if match else None)
            if reply.stderr:
                raise KeyUnavailable()
            return reply.stdout
        if self._process is None:
            self._process=subprocess.Popen([str(self.helper),'--'+mode+'-keychain-broker'],
                stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,bufsize=0,env={})
            os.set_blocking(self._process.stdin.fileno(),False)
        process=self._process
        deadline=time.monotonic()+10
        data=memoryview(request+b'\n')
        output=bytearray()
        while data:
            if not select.select([], [process.stdin], [], max(0,deadline-time.monotonic()))[1]:
                raise KeyUnavailable()
            data=data[os.write(process.stdin.fileno(),data):]
        while len(output)<=4096:
            if not select.select([process.stdout], [], [], max(0,deadline-time.monotonic()))[0]:
                raise KeyUnavailable()
            chunk=os.read(process.stdout.fileno(),4097-len(output))
            if not chunk:
                break
            output.extend(chunk)
            if b'\n' in output:
                if output.count(b'\n')==1 and output.endswith(b'\n') and process.poll() is None:
                    return bytes(output[:-1])
                break
        raise KeyUnavailable()

    def _call(self,action,purpose,key_id,**fields):
        valid_uuid(key_id)
        if purpose not in PURPOSES:
            raise KeyUnavailable()
        mode='synthetic' if self.scope=='rm3synthetic' else 'personal'
        request=dict(action=action,warehouse_id=self.warehouse_id,key_id=key_id,purpose=purpose,**fields)
        request[mode]=True
        with getattr(self,'_lock',nullcontext()):
            try:
                raw=self._exchange(mode,json.dumps(request).encode())
                if len(raw)>4096:
                    raise KeyUnavailable()
                value=json.loads(raw,object_pairs_hook=unique_fields)
                if not isinstance(value,dict):
                    raise KeyUnavailable()
                if 'error' in value:
                    status=value.get('status')
                    raise KeyUnavailable(status if type(status) is int else None)
                field={'create':'created','delete':'deleted','load':'key','public':'public','sign':'signature'}[action]
                if set(value)!={field}:
                    raise KeyUnavailable()
                if action in ('create','delete'):
                    if value[field] is not True:
                        raise KeyUnavailable()
                    return True
                return unb64(value[field],64 if action=='sign' else 32)
            except KeyUnavailable:
                self._close()
                raise
            except (OSError,subprocess.TimeoutExpired,ValueError):
                self._close()
                raise KeyUnavailable() from None

    def load(self,purpose,key_id):
        return self._call('load',purpose,key_id)

    def create(self,purpose,key_id):
        self._call('create',purpose,key_id)

    def delete(self,purpose,key_id):
        self._call('delete',purpose,key_id)

    def public(self,purpose,key_id):
        return self._call('public',purpose,key_id)

    def sign_admin(self,key_id,payload):
        return self._sign('admin',key_id,payload)

    def sign_result(self,key_id,payload):
        return self._sign('result_signing',key_id,payload)

    def sign_daily(self,key_id,payload):
        return self._sign('daily_signing',key_id,payload)

    def _sign(self,purpose,key_id,payload):
        limit=704*1024 if purpose=='daily_signing' else 8192
        if not isinstance(payload,bytes) or not 0<len(payload)<=limit:
            raise KeyUnavailable()
        return self._call('sign',purpose,key_id,payload=b64(payload))


class FileKeys:
    """Explicit file-backed provider for a service-owned private directory."""

    def __init__(self,directory):
        self.directory=Path(directory)
        if not self.directory.is_absolute():
            raise KeyUnavailable()
        with self._directory(exclusive=True) as directory:
            self._discard_stages(directory)

    @contextmanager
    def _directory(self,*,exclusive=False):
        fd=None
        try:
            fd=os.open(self.directory,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
            info=os.fstat(fd)
            if info.st_uid!=os.geteuid() or stat.S_IMODE(info.st_mode)!=0o700:
                raise KeyUnavailable()
            fcntl.flock(fd,fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
            yield fd
        except OSError:
            raise KeyUnavailable() from None
        finally:
            if fd is not None:
                os.close(fd)

    @staticmethod
    def _name(purpose,key_id):
        if purpose not in PURPOSES:
            raise KeyUnavailable()
        return purpose+'-'+valid_uuid(key_id)+'.key'

    @staticmethod
    def _check_file(fd):
        info=os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode)!=0o600
                or info.st_uid!=os.geteuid() or info.st_nlink!=1):
            raise KeyUnavailable()
        return info

    @staticmethod
    def _discard_stages(directory):
        removed=False
        for name in os.listdir(directory):
            if not name.startswith('.stage-'):
                continue
            info=os.stat(name,dir_fd=directory,follow_symlinks=False)
            if stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and not info.st_mode&0o077:
                os.unlink(name,dir_fd=directory)
                removed=True
        if removed:
            os.fsync(directory)

    def load(self,purpose,key_id):
        with self._directory() as directory:
            try:
                fd=os.open(self._name(purpose,key_id),os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=directory)
            except FileNotFoundError:
                raise KeyUnavailable(ITEM_NOT_FOUND) from None
            with os.fdopen(fd,'rb') as file:
                self._check_file(file.fileno())
                key=file.read(33)
                if len(key)!=32:
                    raise KeyUnavailable()
                return key

    def create(self,purpose,key_id):
        name=self._name(purpose,key_id)
        stage=f'.stage-{purpose}-{uuid.uuid4()}'
        with self._directory(exclusive=True) as directory:
            fd=os.open(stage,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600,dir_fd=directory)
            try:
                with os.fdopen(fd,'wb') as file:
                    os.fchmod(file.fileno(),0o600)
                    file.write(os.urandom(32))
                    file.flush()
                    os.fsync(file.fileno())
                os.link(stage,name,src_dir_fd=directory,dst_dir_fd=directory)
            finally:
                os.unlink(stage,dir_fd=directory)
            os.fsync(directory)

    def recover_uninitialized(self,key_ids):
        """Recover partial final files left by older, non-atomic key writes."""
        with self._directory(exclusive=True) as directory:
            for purpose,key_id in key_ids.items():
                name=self._name(purpose,key_id)
                try:
                    fd=os.open(name,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=directory)
                except FileNotFoundError:
                    continue
                with os.fdopen(fd,'rb') as file:
                    if self._check_file(file.fileno()).st_size<32:
                        os.unlink(name,dir_fd=directory)
            os.fsync(directory)

    def delete(self,purpose,key_id):
        with self._directory(exclusive=True) as directory:
            try:
                fd=os.open(self._name(purpose,key_id),os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=directory)
            except FileNotFoundError:
                return
            with os.fdopen(fd,'rb') as file:
                self._check_file(file.fileno())
                os.unlink(self._name(purpose,key_id),dir_fd=directory)
                os.fsync(directory)

    def public(self,purpose,key_id):
        if purpose=='recipient':
            kind=x25519.X25519PrivateKey
        elif purpose in ('receipt','admin','result_signing','daily_signing'):
            kind=ed25519.Ed25519PrivateKey
        else:
            raise KeyUnavailable()
        return kind.from_private_bytes(self.load(purpose,key_id)).public_key().public_bytes_raw()

    def sign_admin(self,key_id,payload):
        return ed25519.Ed25519PrivateKey.from_private_bytes(self.load('admin',key_id)).sign(payload)

    def sign_daily(self,key_id,payload):
        return ed25519.Ed25519PrivateKey.from_private_bytes(self.load('daily_signing',key_id)).sign(payload)

    def close(self):
        pass


def key_provider(config, native=NativeKeys):
    if config.key_provider=='file':
        return FileKeys(config.key_directory)
    options={'broker':True} if config.keychain_broker else {}
    return native(config.helper,config.warehouse_id,scope='rm3synthetic' if config.synthetic_only else 'personal',**options)
