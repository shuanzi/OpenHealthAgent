"""Disposable client container; all inputs arrive on stdin, never in image layers."""
import concurrent.futures
import hashlib
import hmac
import json
import socket
import sys
import time
import uuid
import urllib.error
import urllib.request

from health_server.relay_crypto import canonical, b64, unb64


def main():
    if not __debug__:
        raise SystemExit('Relay runtime probe requires non-optimized Python')
    plan=json.load(sys.stdin)
    phase=plan.get('phase') if isinstance(plan,dict) else None
    if phase not in ('core_a1','core_a2','before_restart','after_restart'):
        raise SystemExit('unknown relay probe phase')
    origin='http://relay:8080'
    def call(method,path,body=b'',credential=None,nonce=None):
        headers={}
        if credential:
            stamp=str(int(time.time()));nonce=nonce or str(uuid.uuid4())
            message='\n'.join(['OHA-RELAY-HTTP-v1',method,path,credential['principal_id'],credential['key_id'],stamp,nonce,hashlib.sha256(body).hexdigest()])
            headers={'X-Relay-Principal-Id':credential['principal_id'],'X-Relay-Key-Id':credential['key_id'],
                'X-Relay-Timestamp':stamp,'X-Relay-Nonce':nonce,
                'X-Relay-Signature':b64(hmac.digest(unb64(credential['secret'],32),message.encode(),'sha256'))}
        try:
            with urllib.request.urlopen(urllib.request.Request(origin+path,data=body if method!='GET' else None,headers=headers,method=method),timeout=35) as response:
                return response.status,json.loads(response.read() or b'null')
        except urllib.error.HTTPError as error:
            return error.code,json.loads(error.read() or b'null')
    u,c=plan['credentials'];raw=canonical(plan['envelope']);eid=plan['envelope']['header']['envelope_id']
    for attempt in range(50):
        try:
            assert call('GET','/healthz')==(200,{'status':'ok'});break
        except (OSError,AssertionError):time.sleep(.1)
    else:raise AssertionError('runtime not ready')
    if phase=='core_a1':
        assert call('POST','/relay/v1/envelopes',raw)[0]==401
        assert call('POST','/relay/v1/envelopes',raw,c)[0]==401
        code,a1=call('POST','/relay/v1/envelopes',raw,u,plan['nonce'])
        assert code==202 and a1['status']=='queued'
        assert call('POST','/relay/v1/envelopes',raw,u,plan['nonce'])[0]==409
        assert call('GET','/relay/v1/envelopes/'+eid,b'',u)[1]==a1
        result={'status':'PASS','phase':plan['phase'],'a1_queued':True,'hmac_and_replay':True}
    elif phase=='core_a2':
        code,claim=call('POST','/relay/v1/claims',b'{"limit":1}',c)
        assert code==200 and canonical(claim['envelope'])==raw
        body=canonical({'lease_id':claim['lease_id'],'receipt':plan['receipt']})
        code,status=call('POST','/relay/v1/envelopes/'+eid+'/receipt',body,c)
        assert code==200 and status['status']=='committed' and status['receipt']==plan['receipt']
        assert call('GET','/relay/v1/envelopes/'+eid,b'',u)[1]==status
        result={'status':'PASS','phase':plan['phase'],'claim_and_valid_a2':True}
    elif phase=='before_restart':
        assert call('POST','/relay/v1/envelopes',raw)[0]==401
        assert call('POST','/relay/v1/envelopes',raw,c)[0]==401
        for path in ['/docs','/api/v1/mobile/ingest-batch','/internal/worker/jobs','/admin','/relay%2Fv1/envelopes']:
            assert call('GET',path)[0]==404
        code,a1=call('POST','/relay/v1/envelopes',raw,u,plan['nonce'])
        assert code==202 and a1['status']=='queued'
        assert call('POST','/relay/v1/envelopes',raw,u,plan['nonce'])[0]==409
        assert call('GET','/relay/v1/envelopes/'+eid,b'',u)[1]==a1
        slow_connections=[]
        try:
            for _ in range(31):
                sock=socket.create_connection(('relay',8080),timeout=5)
                sock.sendall(b'GET /healthz HTTP/1.1\r\nHost: relay\r\nX-Slow: ')
                slow_connections.append(sock)
            assert call('GET','/healthz')==(200,{'status':'ok'})
        finally:
            for sock in slow_connections:sock.close()
        for ending in (b'\r\n',b'\n'):
            with socket.create_connection(('relay',8080),timeout=5) as sock:
                sock.sendall(b'GET /healthz? HTTP/1.1'+ending+b'Host: relay\r\n\r\n')
                assert b' 404 ' in sock.recv(4096)
        def slow_header():
            with socket.create_connection(('relay',8080),timeout=20) as sock:
                start=time.monotonic();sock.sendall(b'GET /healthz HTTP/1.1\r\nHost: relay\r\nX-Slow: ')
                assert sock.recv(4096)==b''
                elapsed=time.monotonic()-start
                assert 14<=elapsed<=19
                return round(elapsed,2)
        def slow_body():
            with socket.create_connection(('relay',8080),timeout=20) as sock:
                start=time.monotonic();sock.sendall(b'POST /relay/v1/envelopes HTTP/1.1\r\nHost: relay\r\nContent-Length: 100\r\n\r\nx')
                response=sock.recv(4096);assert b' 408 ' in response
                elapsed=time.monotonic()-start;assert 14<=elapsed<=19
                return round(elapsed,2)
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            first=pool.submit(slow_header);second=pool.submit(slow_body)
            header_seconds=first.result();body_seconds=second.result()
        with socket.create_connection(('relay',8080),timeout=5) as sock:
            sock.sendall(b'GET /healthz HTTP/1.1\r\nHost: relay\r\nX-Big: '+b'x'*17000)
            try:assert sock.recv(4096)==b''
            except ConnectionResetError:pass
        assert call('GET','/healthz')[0]==200
        result={'phase':plan['phase'],'a1_persistent_candidate':True,'header_deadline_seconds':header_seconds,
                'body_deadline_seconds':body_seconds,'oversized_header_rejected':True,'allowlist_hmac':True,
                'probe_with_31_slow_headers':True,'bare_query_rejected':True}
    else:
        # Restart must preserve the original accepted nonce and immutable A1.
        assert call('POST','/relay/v1/envelopes',raw,u,plan['nonce'])[0]==409
        assert call('POST','/relay/v1/envelopes',raw,u)[0]==202
        code,claim=call('POST','/relay/v1/claims',b'{"limit":1}',c)
        assert code==200 and canonical(claim['envelope'])==raw
        assert call('POST','/relay/v1/claims',b'{"limit":1}',c)[0]==204
        body=canonical({'lease_id':claim['lease_id'],'receipt':plan['receipt']})
        code,status=call('POST','/relay/v1/envelopes/'+eid+'/receipt',body,c)
        assert code==200 and status['status']=='committed'
        assert call('POST','/relay/v1/envelopes/'+eid+'/receipt',body,c)==(code,status)
        assert call('GET','/relay/v1/envelopes/'+eid,b'',u)[1]==status
        result={'phase':plan['phase'],'nonce_retained':True,'a1_retained':True,'claim_a2_verified':True,'same_receipt_retry':True}
    print(json.dumps(result))


if __name__=='__main__':main()
