"""Single-replica, non-root synthetic relay. No private processor or model routes."""
import asyncio
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import sys
import socket

import uvicorn

from .http_protocol import PublicProtocol
from .relay_api import RelayApp
from .relay_config import RelayConfig, RelayConfigError
from .relay_queue import RelayQueue


class RelayProtocol(PublicProtocol):
    def data_received(self,data):
        if self.header is not None:
            prefix=bytes(self.header)+data[:self.max_header-len(self.header)]
            line,separator,_=prefix.partition(b"\n")
            parts=line.removesuffix(b"\r").split(b" ")
            # ASGI loses a bare '?' delimiter. Reject it at the wire boundary,
            # just like a nonempty query, before h11 normalizes the target.
            if separator and len(parts)==3 and b"?" in parts[1]:
                body=b'{"error":"relay_request_rejected"}'
                self.transport.write(b'HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: '+str(len(body)).encode()+b'\r\n\r\n'+body)
                self.transport.close()
                return
        super().data_received(data)


@contextmanager
def runtime_lock(root):
    path=root/'.runtime.lock'
    fd=os.open(path,os.O_RDWR|os.O_NOFOLLOW,0o600)
    try:
        try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:raise RelayConfigError('relay already running') from None
        yield
    finally:os.close(fd)


async def serve():
    os.umask(0o077)
    if os.geteuid()==0:raise RelayConfigError('non-root relay required')
    config=RelayConfig.from_env()
    # Require a mounted data directory; starting on an ephemeral container path
    # must never silently create or replace a queue.
    mounts=Path('/proc/self/mountinfo')
    if not mounts.is_file() or not any(line.split()[4]=='/data' for line in mounts.read_text().splitlines()):
        raise RelayConfigError('mounted relay volume required')
    port=int(os.environ.get('PORT','8080'))
    if port!=8080:raise RelayConfigError('relay listener must use 8080')
    with runtime_lock(config.root), socket.create_server(('::',port),family=socket.AF_INET6,dualstack_ipv6=True) as listener:
        queue=RelayQueue(config)
        app=RelayApp(queue)
        server=uvicorn.Server(uvicorn.Config(app,host='0.0.0.0',port=port,http=RelayProtocol,
            ws='none',lifespan='off',access_log=False,server_header=False,proxy_headers=False,
            log_level='critical',timeout_graceful_shutdown=25,backlog=64,
            headers=[('connection','close'),('cache-control','no-store')]))
        async def sweep():
            while True:
                await asyncio.to_thread(queue.sweep)
                await asyncio.sleep(300)
        cleaning=asyncio.create_task(sweep())
        serving=asyncio.create_task(server.serve(sockets=[listener]))
        try:
            await asyncio.wait([cleaning,serving],return_when=asyncio.FIRST_COMPLETED)
            # A failed sweeper also stops the runtime; never run indefinitely
            # without the promised expiry maintenance.
            server.should_exit=True
            await serving
            if cleaning.done():cleaning.result()
        finally:
            cleaning.cancel()
            await asyncio.gather(cleaning,return_exceptions=True)
            if app.pending:await asyncio.gather(*app.pending,return_exceptions=True)


if __name__=='__main__':
    try:asyncio.run(serve())
    except Exception:sys.exit('Synthetic relay startup or runtime failed')
