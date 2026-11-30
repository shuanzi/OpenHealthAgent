"""Logged-in user's owner: loopback API and sequential outbound pull."""
import argparse
import asyncio
import os
from pathlib import Path
import socket
import sys

import uvicorn

from .mac_api import MacAPI
from .mac_config import MacConfig,MacConfigError
from .mac_keys import NativeKeys
from .mac_relay import MacPuller
from .mac_store import MacWarehouse
from .http_protocol import PublicProtocol
from .relay_runtime import RelayProtocol,runtime_lock


class MacLocalProtocol(RelayProtocol):
    """Keep legacy query rejection; let desktop queries reach its ASGI gate."""

    def data_received(self,data):
        if self.header is not None:
            prefix=bytes(self.header)+data[:self.max_header-len(self.header)]
            line,separator,_=prefix.partition(b'\n')
            parts=line.removesuffix(b'\r').split(b' ')
            if separator and len(parts)==3 and parts[1].partition(b'?')[0].startswith(b'/local/v2/'):
                return PublicProtocol.data_received(self,data)
        return super().data_received(data)

    def handle_events(self):
        super().handle_events()
        if getattr(self,'scope',{}).get('raw_path',b'').startswith(b'/local/v2/'):
            # Uvicorn prepends its defaults without deduplicating ASGI headers.
            # Copy only this cycle's list; keep shared defaults and v1 intact.
            self.cycle.default_headers=[item for item in self.cycle.default_headers if item[0].lower()!=b'cache-control']


def local_server_config(app):
    return uvicorn.Config(app,http=MacLocalProtocol,ws='none',lifespan='off',access_log=False,
        server_header=False,proxy_headers=False,log_level='critical',timeout_graceful_shutdown=25,
        headers=[('connection','close'),('cache-control','no-store')])


async def run_cycles(puller):
    while True:
        job=asyncio.create_task(asyncio.to_thread(puller.cycle))
        try:delay=await asyncio.shield(job)
        except asyncio.CancelledError:
            await job
            raise
        await asyncio.sleep(delay)


async def serve(config):
    if sys.platform!='darwin' or os.getuid()==0:raise MacConfigError('logged-in native Mac user required')
    os.umask(0o077)
    keys=NativeKeys(config.helper,config.warehouse_id,scope='rm3synthetic' if config.synthetic_only else 'personal')
    with runtime_lock(config.root),socket.create_server(('127.0.0.1',config.port)) as listener:
        warehouse=MacWarehouse(config,keys,allow_paused=True);puller=MacPuller(warehouse);app=MacAPI(warehouse,puller)
        server=uvicorn.Server(local_server_config(app))
        serving=asyncio.create_task(server.serve(sockets=[listener]));pulling=asyncio.create_task(run_cycles(puller))
        loops = [pulling]
        if config.results_enabled:
            from .mac_results import MacResultPublisher
            loops.append(asyncio.create_task(run_cycles(MacResultPublisher(warehouse))))
        try:
            await asyncio.wait([serving, *loops],return_when=asyncio.FIRST_COMPLETED)
            server.should_exit=True;await serving
            for loop in loops:
                if loop.done():
                    loop.result()
        finally:
            for loop in loops:
                loop.cancel()
            await asyncio.gather(*loops,return_exceptions=True)
            if app.pending:await asyncio.gather(*app.pending,return_exceptions=True)
            assert warehouse.open_connections==0


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path,required=True)
    args=parser.parse_args();asyncio.run(serve(MacConfig.read(args.config)))


if __name__=='__main__':
    try:main()
    except Exception:sys.exit('Mac owner startup or runtime failed')
