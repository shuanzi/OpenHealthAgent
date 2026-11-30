"""Loopback owner API: isolated worker tasks and trusted desktop read projections."""
import asyncio
from collections import deque
import re
import time
from urllib.parse import parse_qsl

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse,Response

from .mac_jobs import MacJobs
from .mac_desktop_read import MacDesktopRead,DesktopRequestError,DesktopTooLarge
from .mac_keys import KeyUnavailable
from .mac_store import MacConflict,MacUnauthorized
from .relay_crypto import decode_canonical,unb64,ProtocolError


class MacAPI:
    def __init__(self,warehouse,puller):
        self.warehouse=warehouse;self.puller=puller;self.jobs=MacJobs(warehouse);self.active=0;self.pending=set()
        self.desktop=MacDesktopRead(warehouse,puller)
        self.desktop_active=0;self.desktop_requests=deque()

    def desktop_dispatch(self,scope,params):
        try:
            values=[v for k,v in scope['headers'] if k.lower()==b'authorization']
            if len(values)!=1 or not values[0].startswith(b'Bearer '):raise MacUnauthorized()
            try:token=unb64(values[0][7:].decode('ascii'),32)
            except (ValueError,UnicodeError):raise MacUnauthorized() from None
            path=scope['raw_path'].decode('ascii')
            try:
                with self.warehouse.read_snapshot() as db:
                    self.warehouse.authorize_desktop(db,token)
                    result=self.desktop.query(db,path,params)
            except KeyUnavailable:
                self.warehouse.authorize_desktop_cached(token)
                if path!='/local/v2/status':return JSONResponse({'error':'paused_key'},503)
                if params:raise DesktopRequestError()
                result=self.desktop.status()
            # Provisioning metadata I/O must not prolong a DB snapshot.
            if path=='/local/v2/status':result['signing_profiles']=self.desktop.signing_profiles()
            return JSONResponse(result) if result is not None else JSONResponse({'error':'not_found'},404)
        except MacUnauthorized:return JSONResponse({'error':'unauthorized'},401)
        except (DesktopRequestError,UnicodeError):return JSONResponse({'error':'invalid_request'},400)
        except DesktopTooLarge:return JSONResponse({'error':'response_too_large'},503)
        except Exception:return JSONResponse({'error':'local_storage_unavailable'},503)

    def desktop_boundary(self,scope):
        headers=scope['headers']
        hosts=[value for key,value in headers if key.lower()==b'host']
        if len(hosts)!=1:return JSONResponse({'error':'forbidden'},403),None
        try:
            host=hosts[0].decode('ascii').lower()
            if not re.fullmatch(r'(127\.0\.0\.1|localhost)(:[0-9]{1,5})?',host):raise ValueError()
            if ':' in host and not 1<=int(host.rsplit(':',1)[1])<=65535:raise ValueError()
            origins=[value for key,value in headers if key.lower()==b'origin']
            expected=f'http://127.0.0.1:{self.warehouse.config.port}'.encode()
            if origins and origins!=[expected]:raise ValueError()
        except (ValueError,UnicodeError):return JSONResponse({'error':'forbidden'},403),None
        if scope['method']!='GET':return JSONResponse({'error':'method_not_allowed'},405),None
        try:
            raw=scope.get('query_string',b'')
            if len(raw)>4096 or re.search(rb'%(?![0-9A-Fa-f]{2})',raw):raise ValueError()
            pairs=parse_qsl(raw.decode('ascii'),keep_blank_values=True,strict_parsing=True,encoding='utf-8',errors='strict',max_num_fields=12)
            params=dict(pairs)
            if len(params)!=len(pairs) or any(key.lower() in ('token','access_token','authorization') for key in params):raise ValueError()
        except (ValueError,UnicodeError):return JSONResponse({'error':'invalid_request'},400),None
        return None,params

    def desktop_finished(self,job):
        self.pending.discard(job);self.desktop_active-=1
        if not job.cancelled():job.exception()

    async def desktop_call(self,scope,receive,send):
        response,params=self.desktop_boundary(scope)
        if response is None:
            now=time.monotonic()
            while self.desktop_requests and self.desktop_requests[0]<=now-60:self.desktop_requests.popleft()
            if len(self.desktop_requests)>=240:response=JSONResponse({'error':'rate_limited'},429)
            elif self.desktop_active>=4:response=JSONResponse({'error':'busy'},429)
            else:
                self.desktop_requests.append(now);self.desktop_active+=1
                job=asyncio.create_task(run_in_threadpool(self.desktop_dispatch,scope,params))
                self.pending.add(job);job.add_done_callback(self.desktop_finished)
                response=await asyncio.shield(job)
        response.headers['Cache-Control']='no-store'
        response.headers['X-Content-Type-Options']='nosniff'
        await response(scope,receive,send)

    def dispatch(self,scope,body):
        try:
            values=[v for k,v in scope['headers'] if k.lower()==b'authorization']
            if len(values)!=1 or not values[0].startswith(b'Bearer '):return JSONResponse({'error':'unauthorized'},401)
            try:token=unb64(values[0][7:].decode('ascii'),32)
            except (ValueError,UnicodeError):return JSONResponse({'error':'unauthorized'},401)
            obj=decode_canonical(body,8192)
            path=scope['raw_path'].decode('ascii')
            if path=='/local/v1/tasks/claim':
                if obj!={}:raise ProtocolError()
                result=self.jobs.claim(token)
                return JSONResponse(result) if result else Response(status_code=204)
            parts=path.split('/');action=parts[-1];job_id=parts[-2]
            fields={'lease_id','result'} if action=='complete' else {'lease_id'}
            if set(obj)!=fields:raise ProtocolError()
            if action=='complete':self.jobs.complete(job_id,obj['lease_id'],obj['result'],token)
            else:self.jobs.release(job_id,obj['lease_id'],token)
            return JSONResponse({'status':'ok'})
        except MacUnauthorized:return JSONResponse({'error':'unauthorized'},401)
        except MacConflict:return JSONResponse({'error':'state_rejected'},409)
        except (ValueError,TypeError,KeyError):return JSONResponse({'error':'invalid_request'},400)
        except KeyUnavailable:return JSONResponse({'error':'protected_data_unavailable'},503)
        except Exception:return JSONResponse({'error':'local_storage_unavailable'},503)

    def finished(self,job):
        self.pending.discard(job);self.active-=1
        if not job.cancelled():job.exception()

    async def __call__(self,scope,receive,send):
        if scope['type']!='http':return
        path=scope.get('raw_path',b'')
        if path.startswith(b'/local/v2/'):
            await self.desktop_call(scope,receive,send)
            return
        if scope.get('query_string'):response=JSONResponse({'error':'not_found'},404)
        elif path==b'/healthz' and scope['method']=='GET':
            response=JSONResponse({'status':'ok','processor':self.puller.state})
        elif path==b'/local/v1/tasks/claim' or re.fullmatch(rb'/local/v1/tasks/[0-9a-f-]{36}/(complete|release)',path):
            if scope['method']!='POST':response=JSONResponse({'error':'method_not_allowed'},405)
            elif self.active>=4:response=JSONResponse({'error':'busy'},429)
            else:
                self.active+=1
                job=None
                try:
                    body=bytearray()
                    async with asyncio.timeout(15):
                        while True:
                            event=await receive()
                            if event['type']=='http.disconnect':return
                            chunk=event.get('body',b'')
                            if len(body)+len(chunk)>8192:raise ProtocolError()
                            body.extend(chunk)
                            if not event.get('more_body'):break
                    job=asyncio.create_task(run_in_threadpool(self.dispatch,scope,bytes(body)))
                    self.pending.add(job);job.add_done_callback(self.finished)
                    response=await asyncio.shield(job)
                except (TimeoutError,ProtocolError):response=JSONResponse({'error':'invalid_request'},400)
                finally:
                    if job is None:self.active-=1
        else:response=JSONResponse({'error':'not_found'},404)
        await response(scope,receive,send)
