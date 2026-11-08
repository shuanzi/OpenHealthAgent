"""One synthetic relay listener; strict paths and HMAC on every business request."""
import asyncio
import re
import sqlite3

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse, Response

from .relay_crypto import ProtocolError, canonical, decode_canonical
from .relay_queue import RelayError

BODY_SECONDS=15
RESPONSE_SECONDS=30
UUID=r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
ROUTES=[
    (re.compile(rb'/relay/v1/envelopes'), 'POST','upload','enqueue'),
    (re.compile(('/relay/v1/envelopes/('+UUID+')').encode()), 'GET','upload','status'),
    (re.compile(rb'/relay/v1/claims'), 'POST','consumer','claim'),
    (re.compile(('/relay/v1/envelopes/('+UUID+')/receipt').encode()), 'POST','consumer','receipt'),
    (re.compile(('/relay/v1/claims/('+UUID+')/release').encode()), 'POST','consumer','release'),
]


def error_response(status):
    return JSONResponse({'error':'relay_request_rejected'},status_code=status,
                        headers={'Retry-After':'60'} if status==429 else {})


class RelayApp:
    def __init__(self,queue):
        self.queue=queue
        self.in_flight=0
        self.pending=set()

    def _dispatch(self,route,scope,body):
        match,method,role,action=route
        try:
            credential=self.queue.authenticate(scope['headers'],method,scope['raw_path'],body,role)
            if action=='enqueue':
                status,value=self.queue.enqueue(credential,body)
            elif action=='status':
                status,value=200,self.queue.status(credential,match.group(1).decode())
            elif action=='claim':
                obj=decode_canonical(body,8192)
                if set(obj)!={'limit'} or type(obj['limit']) is not int or obj['limit']!=1:raise RelayError(400)
                value=self.queue.claim(credential)
                if value is None:return Response(status_code=204)
                status=200
            elif action=='receipt':
                obj=decode_canonical(body,8192)
                if set(obj)!={'lease_id','receipt'}:raise RelayError(400)
                status,value=200,self.queue.submit_receipt(credential,match.group(1).decode(),obj['lease_id'],canonical(obj['receipt']))
            else:
                obj=decode_canonical(body,8192)
                if set(obj)!={'reason'} or not isinstance(obj['reason'],str):raise RelayError(400)
                status,value=200,self.queue.release(credential,match.group(1).decode(),obj['reason'])
            return JSONResponse(value,status_code=status)
        except RelayError as error:return error_response(error.status)
        except ProtocolError:return error_response(400)
        except (sqlite3.Error,OSError):return error_response(507)
        except Exception:return error_response(503)  # Never echo input/SQL/key diagnostics.

    def _finished(self,job):
        self.pending.discard(job)
        self.in_flight-=1
        if not job.cancelled():job.exception()

    async def __call__(self,scope,receive,send):
        if scope['type']!='http':return
        path=scope.get('raw_path',b'')
        method=scope['method']
        route=None
        if scope.get('query_string'):
            response=error_response(404)
        elif path==b'/healthz':
            response=JSONResponse({'status':'ok'}) if method=='GET' else error_response(405)
        else:
            for expression,allowed,role,action in ROUTES:
                match=expression.fullmatch(path)
                if match:
                    route=(match,allowed,role,action)
                    break
            response=error_response(404 if route is None else 405)
        if route is None or method!=route[1]:
            return await response(scope,receive,send)
        if self.in_flight>=4:
            return await error_response(429)(scope,receive,send)
        self.in_flight+=1
        job=None
        try:
            limit=1024*1024 if route[-1]=='enqueue' else 8192
            lengths=[v for k,v in scope['headers'] if k.lower()==b'content-length']
            encodings=[v for k,v in scope['headers'] if k.lower()==b'content-encoding']
            if encodings and encodings!=[b'identity']:raise RelayError(415)
            if len(lengths)>1 or (lengths and (not lengths[0].isdigit() or len(lengths[0])>12 or int(lengths[0])>limit)):
                raise RelayError(413)
            body=bytearray()
            async with asyncio.timeout(BODY_SECONDS):
                while True:
                    event=await receive()
                    if event['type']=='http.disconnect':return
                    chunk=event.get('body',b'')
                    if len(body)+len(chunk)>limit:raise RelayError(413)
                    body.extend(chunk)
                    if not event.get('more_body'):break
            if method=='GET' and body:raise RelayError(400)
            job=asyncio.create_task(run_in_threadpool(self._dispatch,route,scope,bytes(body)))
            self.pending.add(job);job.add_done_callback(self._finished)
            # A response deadline does not cancel the write or release its slot.
            response=await asyncio.wait_for(asyncio.shield(job),timeout=RESPONSE_SECONDS)
            await response(scope,receive,send)
        except RelayError as error:await error_response(error.status)(scope,receive,send)
        except TimeoutError:await error_response(503 if job else 408)(scope,receive,send)
        finally:
            if job is None:self.in_flight-=1
