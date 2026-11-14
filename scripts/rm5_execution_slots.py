"""Isolated loopback probe: real 30s deadline, controlled synthetic dispatch.

Run only in the disposable probe service, never in the relay process. This tests
the deployed RelayApp implementation, not Railway Edge or real queue latency.
"""
import asyncio
import socket
import threading
import time
from types import SimpleNamespace
import uuid

import uvicorn

from health_server.relay_api import RelayApp, RESPONSE_SECONDS
from health_server.relay_queue import RelayError
from health_server.relay_runtime import RelayProtocol
from rm5_boundary_probe import request


class EmptyQueue:
    config = SimpleNamespace(results_enabled=False)

    def authenticate(self, *args):
        raise RelayError(401)


async def check():
    if not __debug__ or RESPONSE_SECONDS != 30:
        raise RuntimeError('real deadline required')
    app=RelayApp(EmptyQueue())
    release=threading.Event()
    original=app._dispatch
    def controlled(*args):
        if not release.wait(50): raise RuntimeError('controlled dispatch deadline')
        return original(*args)
    app._dispatch=controlled
    listener=socket.create_server(('127.0.0.1',0))
    origin='http://127.0.0.1:'+str(listener.getsockname()[1])
    server=uvicorn.Server(uvicorn.Config(app,http=RelayProtocol,lifespan='off',ws='none',
                         access_log=False,log_level='critical',headers=[('connection','close')]))
    serving=asyncio.create_task(server.serve(sockets=[listener]))
    path='/relay/v1/envelopes/'+str(uuid.uuid4())
    async def get(target):return await asyncio.to_thread(request,origin,'GET',target,local=True)
    try:
        for _ in range(100):
            if server.started:break
            await asyncio.sleep(.05)
        assert server.started
        start=time.monotonic()
        replies=await asyncio.gather(*(get(path) for _ in range(4)))
        elapsed=time.monotonic()-start
        assert 29<=elapsed<=40 and [r[0] for r in replies]==[503]*4
        assert app.in_flight==4 and len(app.pending)==4
        assert (await get(path))[0]==429
        assert await get('/healthz')==(200,{'status':'ok'})
        release.set()
        await asyncio.gather(*tuple(app.pending))
        await asyncio.sleep(0)
        assert app.in_flight==0 and not app.pending
        assert (await get(path))[0]==401
        return {'status':'PASS','deadline_seconds':round(elapsed,3),
                'slots_held_after_response':4,'slots_after_execution':0,
                'overload_status':429,'after_release_status':401,'healthz_status':200,
                'scope':'probe loopback with controlled dispatch; not public relay traffic',
                'model_calls':0}
    finally:
        release.set()
        if app.pending:await asyncio.gather(*tuple(app.pending),return_exceptions=True)
        server.should_exit=True
        await serving
        listener.close()


if __name__=='__main__':
    import json
    print(json.dumps(asyncio.run(check())))
