"""Logged-in user's owner: loopback API and sequential outbound pull."""
import argparse
import asyncio
from contextlib import ExitStack, nullcontext
import logging
import os
from pathlib import Path
import signal
import socket
import sys

import uvicorn

from .mac_api import MacAPI
from .mac_agent_api import PREFIX as AGENT_PREFIX
from .mac_config import MacConfig,MacConfigError
from .mac_keys import key_provider
from .mac_relay import MacPuller
from .mac_runtime_binding import BINDING_FILE,publish_binding
from .mac_store import MacWarehouse
from .mac_webhooks import WebhookDispatcher
from .mac_schedules import ScheduleEngine
from .http_protocol import PublicProtocol
from .relay_runtime import RelayProtocol,runtime_lock


class MacLocalProtocol(RelayProtocol):
    """Keep legacy query rejection; let desktop queries reach its ASGI gate."""

    def data_received(self,data):
        if self.header is not None:
            prefix=bytes(self.header)+data[:self.max_header-len(self.header)]
            line,separator,_=prefix.partition(b'\n')
            parts=line.removesuffix(b'\r').split(b' ')
            if (separator and len(parts)==3 and
                    (parts[1].partition(b'?')[0].startswith(AGENT_PREFIX) or
                     (parts[1].partition(b'?')[0].startswith(b'/local/v2/') and
                      not (parts[0]==b'POST' and b'?' in parts[1])))):
                return PublicProtocol.data_received(self,data)
        return super().data_received(data)

    def handle_events(self):
        super().handle_events()
        if getattr(self,'scope',{}).get('raw_path',b'').startswith((b'/local/v2/',AGENT_PREFIX)):
            # Uvicorn prepends its defaults without deduplicating ASGI headers.
            # Copy only this cycle's list; keep shared defaults and v1 intact.
            self.cycle.default_headers=[item for item in self.cycle.default_headers if item[0].lower()!=b'cache-control']


def local_server_config(app, *, ssl_certfile=None, ssl_keyfile=None):
    return uvicorn.Config(app,http=MacLocalProtocol,ws='none',lifespan='off',access_log=False,
        server_header=False,proxy_headers=False,log_level='critical',timeout_graceful_shutdown=25,
        headers=[('connection','close'),('cache-control','no-store')],
        ssl_certfile=ssl_certfile,ssl_keyfile=ssl_keyfile,ssl_keyfile_password='' if ssl_keyfile else None)


class MacListenerServer(uvicorn.Server):
    def capture_signals(self):
        # The owner task coordinates cleanup before releasing the loopback port.
        return nullcontext()


def agent_listener(config):
    host, port = config.agent_listen_host, config.agent_effective_port
    for family, _, _, _, address in socket.getaddrinfo(host, port, type=socket.SOCK_STREAM):
        try:
            return socket.create_server(address, family=family)
        except OSError:
            continue
    raise MacConfigError('cannot bind Agent listener')


async def run_cycles(puller, *, asynchronous=False, isolate_errors=False, component="agent_schedule"):
    failed = False
    # Recovery belongs to the protected cycle, including one completing
    # while the listener drains outstanding work during shutdown.
    async def cycle():
        nonlocal failed
        try:
            delay = await (puller.cycle() if asynchronous else asyncio.to_thread(puller.cycle))
        except Exception as error:
            if not isolate_errors:
                raise
            # Exception messages/tracebacks can carry health values or secrets.
            # Keep diagnostics to a component and exception class only.
            logging.getLogger(__name__).error('mac.background_cycle_failed', extra={
                'component': component, 'error_type': type(error).__name__, 'retry_seconds': 60})
            failed, delay = True, 60
        else:
            if failed:
                logging.getLogger(__name__).info('mac.background_cycle_recovered', extra={'component': component})
                failed = False
        return delay

    while True:
        job = asyncio.create_task(cycle())
        try:
            delay = await asyncio.shield(job)
        except asyncio.CancelledError:
            await job
            raise
        await asyncio.sleep(delay)


async def serve(config):
    if os.getuid()==0 or (sys.platform!='darwin' and config.key_provider!='file'):
        raise MacConfigError('native Mac user or explicit file provider required')
    os.umask(0o077)
    keys=key_provider(config)
    try:
        with runtime_lock(config.root):
            warehouse=MacWarehouse(config,keys,allow_paused=True)
            (config.root/BINDING_FILE).unlink(missing_ok=True)
            puller=MacPuller(warehouse)
            app=MacAPI(warehouse,puller)
            with ExitStack() as sockets:
                listener=sockets.enter_context(socket.create_server(('127.0.0.1',config.port)))
                server=MacListenerServer(local_server_config(app))
                # Uvicorn owns its copy. Keep the port reserved until the proof is gone.
                servers=[(server,sockets.enter_context(listener.dup()))]
                if app.agent is not None and config.agent_separate:
                    listener=sockets.enter_context(agent_listener(config))
                    agent_config=local_server_config(app.agent,ssl_certfile=config.agent_tls_certfile,
                                                     ssl_keyfile=config.agent_tls_keyfile)
                    servers.append((MacListenerServer(agent_config),listener))
                sockets.enter_context(publish_binding(config))
                serving=[asyncio.create_task(server.serve(sockets=[listener])) for server,listener in servers]
                loops=[asyncio.create_task(run_cycles(puller))]
                if app.family_admin is not None:
                    loops.append(asyncio.create_task(run_cycles(app.family_admin)))
                    from .mac_daily import MacDailyPublisher
                    loops.append(asyncio.create_task(run_cycles(app.family_admin.daily, isolate_errors=True, component="daily_admin")))
                    publisher = MacDailyPublisher(warehouse, receipt_in_flight=lambda:
                                                  puller.pending is not None and puller.lease_valid())
                    loops.append(asyncio.create_task(run_cycles(publisher, isolate_errors=True, component="daily_publish")))
                    loops.append(asyncio.create_task(run_cycles(WebhookDispatcher(warehouse),asynchronous=True)))
                    loops.append(asyncio.create_task(run_cycles(ScheduleEngine(warehouse),isolate_errors=True)))
                if config.results_enabled:
                    from .mac_results import MacResultPublisher
                    loops.append(asyncio.create_task(run_cycles(MacResultPublisher(warehouse))))
                try:
                    done,_=await asyncio.wait([*serving,*loops],return_when=asyncio.FIRST_COMPLETED)
                    for task in done:
                        task.result()
                finally:
                    for server,_ in servers:
                        server.should_exit=True
                    for loop in loops:
                        loop.cancel()
                    await asyncio.gather(*serving,*loops,return_exceptions=True)
                    pending=app.pending | (app.agent.pending if app.agent is not None else set())
                    if pending:
                        await asyncio.gather(*pending,return_exceptions=True)
                    assert warehouse.open_connections==0
    finally:
        keys.close()


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path,required=True)
    args=parser.parse_args();asyncio.run(_serve_until_terminated(MacConfig.read(args.config)))


async def _serve_until_terminated(config):
    loop=asyncio.get_running_loop()
    loop.add_signal_handler(signal.SIGTERM,asyncio.current_task().cancel)
    try:
        await serve(config)
    except asyncio.CancelledError:
        pass
    finally:
        loop.remove_signal_handler(signal.SIGTERM)


if __name__=='__main__':
    try:main()
    except Exception:sys.exit('Mac owner startup or runtime failed')
