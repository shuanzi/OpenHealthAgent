"""Loopback owner API: isolated worker tasks and trusted desktop read projections."""
import asyncio
from collections import deque
import ipaddress
import re
import time
from urllib.parse import parse_qsl

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse,Response

from .mac_agent_api import MacAgentAPI, PREFIX as AGENT_PREFIX
from .mac_jobs import MacJobs
from .mac_desktop_read import MacDesktopRead,DesktopRequestError,DesktopTooLarge
from .mac_keys import KeyUnavailable
from .mac_family_admin import ADMIN_PATH, INSIGHTS_WRITE_ONLY_PATH, MAILBOX_PATH, AdminError, MacFamilyAdmin
from .mac_store import MacConflict,MacUnauthorized
from .mac_schedules import ScheduleError
from .weekly_review import WeeklyReviewRequestError
from .memory_store import (
    MemoryBudgetExceededError, MemoryConflictError, MemoryFormatError,
    MemoryNotFoundError, MemoryPathError, MemoryValidationError,
)
from .relay_crypto import decode_canonical,decode_object,unb64,valid_uuid,ProtocolError


class MacAPI:
    def __init__(self,warehouse,puller):
        self.warehouse=warehouse;self.puller=puller;self.jobs=MacJobs(warehouse);self.active=0;self.pending=set()
        self.desktop=MacDesktopRead(warehouse,puller)
        self.family_admin=MacFamilyAdmin(warehouse) if warehouse.config.family else None
        self.agent=MacAgentAPI(warehouse,puller) if warehouse.config.family else None
        self.desktop_active=0;self.desktop_requests=deque()

    @staticmethod
    def bearer(scope):
        values=[v for k,v in scope['headers'] if k.lower()==b'authorization']
        if len(values)!=1 or not values[0].startswith(b'Bearer '):
            raise MacUnauthorized()
        try:
            return unb64(values[0][7:].decode('ascii'),32)
        except (ValueError,UnicodeError):
            raise MacUnauthorized() from None

    def desktop_dispatch(self,scope,params):
        try:
            token=self.bearer(scope)
            path=scope['raw_path'].decode('ascii')
            memory_selection=None
            try:
                with self.warehouse.read_snapshot() as db:
                    self.warehouse.authorize_desktop(db,token)
                    if path=='/local/v2/memory':
                        memory_selection=self.desktop.memory_selection(db,params)
                        result=None
                    else:
                        result=self.desktop.query(db,path,params)
            except KeyUnavailable:
                self.warehouse.authorize_desktop_cached(token)
                if path!='/local/v2/status':return JSONResponse({'error':'paused_key'},503)
                if params.keys()-{'member_id'}:raise DesktopRequestError()
                if 'member_id' in params:valid_uuid(params['member_id'])
                result=self.desktop.status()
            # Provisioning metadata I/O must not prolong a DB snapshot.
            if path=='/local/v2/status':result['signing_profiles']=self.desktop.signing_profiles()
            if memory_selection is not None:result=self.desktop.memory(*memory_selection)
            return JSONResponse(result) if result is not None else JSONResponse({'error':'not_found'},404)
        except MacUnauthorized:return JSONResponse({'error':'unauthorized'},401)
        except ScheduleError as error:return JSONResponse(error.body,error.status)
        except WeeklyReviewRequestError as error:return JSONResponse({'error':'invalid_request','message':str(error)},400)
        except AdminError as error:return JSONResponse({'error':'not_found' if error.status==404 else 'invalid_request'},error.status)
        except (DesktopRequestError,ProtocolError,UnicodeError):return JSONResponse({'error':'invalid_request'},400)
        except MemoryPathError:return JSONResponse({'error':'invalid_memory_path'},400)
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
        path=scope['raw_path'].decode('ascii',errors='replace')
        mailbox_read=scope['method']=='GET' and MAILBOX_PATH.fullmatch(path)
        if scope['method']=='POST' or mailbox_read:
            if self.family_admin is None and mailbox_read:
                return JSONResponse({'error':'not_found'},404),None
            if not mailbox_read and (self.family_admin is None or not ADMIN_PATH.fullmatch(path)):
                return JSONResponse({'error':'method_not_allowed'},405),None
            try:
                if not ipaddress.ip_address(scope['client'][0]).is_loopback:
                    raise ValueError()
            except (ValueError,TypeError,KeyError):
                return JSONResponse({'error':'forbidden'},403),None
            if scope.get('query_string'):
                return JSONResponse({'error':'invalid_request'},400),None
            return None,{} if mailbox_read else None
        if scope['method']!='GET':return JSONResponse({'error':'method_not_allowed'},405),None
        if INSIGHTS_WRITE_ONLY_PATH.fullmatch(path):
            return JSONResponse({'error':'method_not_allowed'},405),None
        try:
            raw=scope.get('query_string',b'')
            if len(raw)>4096 or re.search(rb'%(?![0-9A-Fa-f]{2})',raw):raise ValueError()
            pairs=parse_qsl(raw.decode('ascii'),keep_blank_values=True,strict_parsing=True,encoding='utf-8',errors='strict',max_num_fields=12)
            params=dict(pairs)
            if len(params)!=len(pairs) or any(key.lower() in ('token','access_token','authorization') for key in params):raise ValueError()
        except (ValueError,UnicodeError):return JSONResponse({'error':'invalid_request'},400),None
        return None,params

    def admin_dispatch(self,scope,raw):
        try:
            token=self.bearer(scope)
            body={} if scope['method']=='GET' else decode_object(raw,8192)
            status,result=self.family_admin.dispatch(token,scope['raw_path'].decode('ascii'),body)
            return Response(status_code=204) if result is None else JSONResponse(result,status)
        except MacUnauthorized:
            return JSONResponse({'error':'unauthorized'},401)
        except KeyUnavailable:
            try:
                self.warehouse.authorize_desktop_admin_cached(token)
            except MacUnauthorized:
                return JSONResponse({'error':'unauthorized'},401)
            return JSONResponse({'error':'paused_key'},503)
        except ScheduleError as error:
            return JSONResponse(error.body,error.status)
        except MemoryConflictError as error:
            return JSONResponse({'error':'memory_etag_conflict','current_etag':error.current_etag},409)
        except MemoryBudgetExceededError:
            return JSONResponse({'error':'memory_budget_exceeded'},400)
        except MemoryValidationError as error:
            return JSONResponse({'error':error.code},400)
        except MemoryNotFoundError:
            return JSONResponse({'error':'not_found'},404)
        except MemoryFormatError:
            return JSONResponse({'error':'memory_format_corrupted'},422)
        except MemoryPathError:
            return JSONResponse({'error':'invalid_memory_path'},400)
        except AdminError as error:
            return JSONResponse({'error':{400:'invalid_request',404:'not_found',409:'state_rejected',503:'relay_unavailable'}[error.status]},error.status)
        except (ProtocolError,UnicodeError):
            return JSONResponse({'error':'invalid_request'},400)
        except MacConflict:
            return JSONResponse({'error':'state_rejected'},409)
        except Exception:
            return JSONResponse({'error':'local_storage_unavailable'},503)

    async def read_admin_body(self,scope,receive):
        headers=scope['headers']
        content=[v for k,v in headers if k.lower()==b'content-type']
        encoding=[v for k,v in headers if k.lower()==b'content-encoding']
        if len(content)!=1 or content[0].split(b';',1)[0].strip().lower()!=b'application/json' or encoding not in ([],[b'identity']):
            raise ProtocolError()
        body=bytearray()
        async with asyncio.timeout(15):
            while True:
                event=await receive()
                if event['type']=='http.disconnect':
                    raise ProtocolError()
                body.extend(event.get('body',b''))
                if len(body)>8192:
                    raise ProtocolError()
                if not event.get('more_body'):
                    return bytes(body)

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
                job=None
                try:
                    if params is None or MAILBOX_PATH.fullmatch(scope['raw_path'].decode('ascii',errors='replace')):
                        raw=await self.read_admin_body(scope,receive) if params is None else b''
                        dispatch,args=self.admin_dispatch,raw
                    else:
                        dispatch,args=self.desktop_dispatch,params
                    job=asyncio.create_task(run_in_threadpool(dispatch,scope,args))
                    self.pending.add(job);job.add_done_callback(self.desktop_finished)
                    if dispatch==self.desktop_dispatch:
                        try:
                            response=await asyncio.wait_for(asyncio.shield(job),5)
                        except TimeoutError:
                            response=JSONResponse({'error':'local_storage_unavailable'},503)
                    else:
                        response=await asyncio.shield(job)
                except (TimeoutError,ProtocolError):
                    response=JSONResponse({'error':'invalid_request'},400)
                finally:
                    if job is None:
                        self.desktop_active-=1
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
        if path.startswith(AGENT_PREFIX) and self.agent is not None and not self.warehouse.config.agent_separate:
            await self.agent(scope,receive,send)
            return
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
