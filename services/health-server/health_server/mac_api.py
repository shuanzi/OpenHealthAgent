"""Loopback-only owner API. No ingestion, raw data, pairing or management routes."""
import asyncio
import re

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse,Response

from .mac_jobs import MacJobs
from .mac_keys import KeyUnavailable
from .mac_store import MacConflict,MacUnauthorized
from .relay_crypto import decode_canonical,unb64,ProtocolError


class MacAPI:
    def __init__(self,warehouse,puller):
        self.warehouse=warehouse;self.puller=puller;self.jobs=MacJobs(warehouse);self.active=0;self.pending=set()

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
