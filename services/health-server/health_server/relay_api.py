"""One synthetic relay listener; strict paths and HMAC on every business request."""
import asyncio
import re
import sqlite3

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse, Response

from .relay_crypto import MAX_RESULT, ProtocolError, canonical, decode_canonical
from . import relay_daily
from .relay_daily_crypto import MAX_PUBLISH
from .relay_queue import AdminPairingNotFound, RelayError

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

RESULT_PATH = re.compile(('/relay/v1/envelopes/(' + UUID + ')/result').encode())
RESULT_ROUTES = [
    (RESULT_PATH, 'POST', 'consumer', 'publish_result'),
    (RESULT_PATH, 'GET', 'upload', 'get_result'),
]
DAILY_ROUTES = [
    (re.compile(rb'/relay/v1/admin/daily'), 'POST', 'admin', 'daily_admin'),
    (re.compile(rb'/relay/v1/daily/publish'), 'POST', 'consumer', 'daily_publish'),
    (re.compile(rb'/relay/v1/daily/(current|history)'), 'GET', 'upload', 'daily_read'),
]
ADMIN_ROUTES=[
    (re.compile(rb'/relay/v1/admin/pairings'),'POST','admin','enroll'),
    (re.compile(rb'/relay/v1/admin/pairings/revoke'),'POST','admin','revoke'),
]
MAILBOX_ROUTES=[
    (re.compile(path.encode()), 'POST', role, action)
    for path,role,action in (
        ('/relay/v1/admin/status','mailbox_admin','status'),
        ('/relay/v1/admin/pairing-mailboxes','mailbox_admin','create_mailbox'),
        ('/relay/v1/admin/pairing-mailboxes/read','mailbox_admin','read_mailbox'),
        ('/relay/v1/admin/pairing-mailboxes/complete','mailbox_admin','complete_mailbox'),
        ('/relay/v1/pairing-mailboxes/respond','mailbox_phone','respond'),
        ('/relay/v1/pairing-mailboxes/poll','mailbox_phone','poll'),
    )
]
MAILBOX_PATHS={route[0].pattern for route in MAILBOX_ROUTES}
NO_CACHE = {'Cache-Control': 'no-store'}


def error_response(status):
    return JSONResponse({'error':'relay_request_rejected'},status_code=status,
                        headers={'Retry-After':'60'} if status==429 else {})


class RelayApp:
    def __init__(self,queue):
        self.queue=queue
        self.in_flight=0
        self.daily_busy=False
        self.pending=set()

    @property
    def routes(self):
        return (ROUTES + (RESULT_ROUTES if self.queue.config.results_enabled else [])
                + (ADMIN_ROUTES if self.queue.config.admin_key_id else [])
                + (MAILBOX_ROUTES + DAILY_ROUTES if self.queue.config.family else []))

    def _dispatch(self,route,scope,body):
        match,method,role,action=route
        try:
            if action.startswith('daily_'):
                names=[k.lower() for k,_ in scope['headers']]
                if len(set(names)) != len(names):
                    raise RelayError(400)
            if role in ('admin','mailbox_admin','mailbox_phone'):
                media=[v for k,v in scope['headers'] if k.lower()==b'content-type']
                if len(media)!=1 or media[0].split(b';',1)[0].strip().lower()!=b'application/json':
                    raise RelayError(400)
                if action=='daily_admin':
                    return JSONResponse(relay_daily.manage(self.queue,scope['headers'],body),headers=NO_CACHE)
                if role=='mailbox_admin':
                    return JSONResponse(self.queue.manage_mailbox(scope['headers'],body,action),headers=NO_CACHE)
                if role=='mailbox_phone':
                    return JSONResponse(self.queue.phone_mailbox(scope['headers'],body,action),headers=NO_CACHE)
                status,value=self.queue.manage_pairing(scope['headers'],body,action)
                return JSONResponse(value,status_code=status,headers=NO_CACHE)
            credential=self.queue.authenticate(scope['headers'],method,scope['raw_path'],body,role)
            if action=='daily_publish':
                return JSONResponse(relay_daily.publish(self.queue,credential,body),headers=NO_CACHE)
            if action=='daily_read':
                raw=relay_daily.read(self.queue,credential,match.group(1).decode())
                return Response(raw,status_code=204 if raw is None else 200,media_type='application/json',headers=NO_CACHE)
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
            elif action == 'publish_result':
                self.queue.publish_result(credential, match.group(1).decode(), body)
                return Response(status_code=200, headers=NO_CACHE)
            elif action == 'get_result':
                raw = self.queue.get_result(credential, match.group(1).decode())
                return Response(raw, media_type='application/json', headers=NO_CACHE)
            else:
                obj=decode_canonical(body,8192)
                if set(obj)!={'reason'} or not isinstance(obj['reason'],str):raise RelayError(400)
                status,value=200,self.queue.release(credential,match.group(1).decode(),obj['reason'])
            return JSONResponse(value,status_code=status)
        except AdminPairingNotFound as error:
            return JSONResponse(error.body,status_code=error.status,headers=NO_CACHE)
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
        no_cache=path.startswith(b'/relay/v1/daily/') or RESULT_PATH.fullmatch(path) or path.startswith(b'/relay/v1/admin/') or path in MAILBOX_PATHS
        route=None
        if scope.get('query_string'):
            response=error_response(404)
        elif path==b'/healthz':
            response=JSONResponse({'status':'ok'}) if method=='GET' else error_response(405)
        else:
            known_path = False
            for expression, allowed, role, action in self.routes:
                match = expression.fullmatch(path)
                if match:
                    known_path = True
                    if method == allowed:
                        route = (match, allowed, role, action)
                        break
            response = error_response(405 if known_path else 404)
        if route is None:
            if response.status_code==404:
                response=JSONResponse({'error':'not_found'},status_code=404)
            if no_cache:
                response.headers.update(NO_CACHE)
            return await response(scope,receive,send)
        daily=route[-1] in ('daily_publish','daily_read')
        if self.in_flight>=4 or (daily and self.daily_busy):
            response = error_response(429)
            if no_cache:
                response.headers.update(NO_CACHE)
            return await response(scope, receive, send)
        self.in_flight+=1
        if daily:self.daily_busy=True
        job=None
        try:
            limit=4096 if route[2].startswith('mailbox_') else (1024*1024 if route[-1]=='enqueue' else MAX_RESULT)
            if route[-1]=="daily_publish":limit=MAX_PUBLISH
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
            if daily:job.add_done_callback(lambda _:setattr(self,"daily_busy",False))
            # A response deadline does not cancel the write or release its slot.
            response=await asyncio.wait_for(asyncio.shield(job),timeout=RESPONSE_SECONDS)
        except RelayError as error:
            response = error_response(error.status)
        except TimeoutError:
            response = error_response(503 if job else 408)
        finally:
            if job is None:
                self.in_flight-=1
                if daily:self.daily_busy=False
        if no_cache:
            response.headers.update(NO_CACHE)
        await response(scope, receive, send)
