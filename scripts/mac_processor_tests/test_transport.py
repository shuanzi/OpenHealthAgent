"""Actual sockets: malformed responses and slow drips cannot strand the owner."""
from contextlib import contextmanager
import socket
import threading
import time

import pytest

from health_server.mac_http import exchange,HTTPUnavailable
from health_server.mac_relay import RelayClient,RelayUnavailable
from test_store import uid


@contextmanager
def response_server(response,*,drip=False):
    listener=socket.create_server(('127.0.0.1',0));listener.settimeout(5)
    stopped=threading.Event();closed=threading.Event()
    def serve():
        try:
            connection,_=listener.accept()
            with connection:
                connection.recv(16384);connection.sendall(response)
                if drip:
                    while not stopped.wait(.05):connection.sendall(b' ')
        except OSError:pass
        finally:closed.set()
    thread=threading.Thread(target=serve,daemon=True);thread.start()
    try:yield 'http://127.0.0.1:'+str(listener.getsockname()[1]),closed
    finally:
        stopped.set();listener.close();thread.join(5)
        assert not thread.is_alive()


@pytest.mark.parametrize('response',[
    b'not HTTP\r\n\r\n',
    b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nA\r\nxx',
    b'HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n{',
    b'HTTP/1.1 200 OK\r\n\r\n'+b'['*2000+b']'*2000,
    b'HTTP/1.1 200 OK\r\n\r\n{"duplicate":1,"duplicate":2}',
])
def test_malformed_wire_fails_closed(response):
    with response_server(response) as (origin,_):
        client=RelayClient(origin,uid(),uid(),lambda:b'k'*32)
        with pytest.raises(RelayUnavailable):client.request('POST','/relay/v1/claims',b'{"limit":1}')


def test_whole_operation_deadline_kills_drip_request():
    with response_server(b'HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\n',drip=True) as (origin,closed):
        start=time.monotonic()
        with pytest.raises(HTTPUnavailable):exchange(origin,'GET',{},b'',deadline=.5)
        assert time.monotonic()-start<2
        assert closed.wait(2), 'child must close socket before caller starts another request'


def test_redirect_is_not_followed():
    with response_server(b'HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/leak\r\nContent-Length: 0\r\n\r\n') as (origin,_):
        status,body,_=exchange(origin,'GET',{'Authorization':'synthetic-only'},b'')
        assert status==302 and body==b''


def test_transport_recovers_after_previous_failure():
    with response_server(b'HTTP/1.1 204 No Content\r\nDate: Sun, 08 Nov 2026 10:00:00 GMT\r\n\r\n') as (origin,_):
        client=RelayClient(origin,uid(),uid(),lambda:b'k'*32)
        assert client.request('POST','/relay/v1/claims',b'{"limit":1}') is None
        assert client.server_time is not None
