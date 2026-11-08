"""Full 30-second budget on the same ASGI implementation; fault hook stays in tests."""
import asyncio
import threading
import time

import httpx

from health_server.relay_api import RelayApp
from test_queue import setup, keys
from test_api import headers


def test_real_thirty_second_budget_keeps_running_work(setup):
    _,q,_,u,_,raw,*_=setup
    app=RelayApp(q);release=threading.Event();original=app._dispatch
    def slow(*args):
        assert release.wait(40)
        return original(*args)
    app._dispatch=slow
    async def run():
        try:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),base_url='http://relay.test') as client:
                path='/relay/v1/envelopes';start=time.monotonic()
                responses=await asyncio.gather(*(client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000)) for _ in range(4)))
                elapsed=time.monotonic()-start
                assert 30<=elapsed<34 and [r.status_code for r in responses]==[503]*4
                assert app.in_flight==4
                assert (await client.get('/healthz')).status_code==200
                assert (await client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000))).status_code==429
                release.set();await asyncio.gather(*app.pending);await asyncio.sleep(0)
                assert app.in_flight==0
                assert (await client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000))).status_code==202
        finally:release.set()
    asyncio.run(run())
