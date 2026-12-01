"""Bound the entire outbound operation, including DNS/headers/drip-fed bodies.

The disposable network process receives ciphertext and already-signed headers on
stdin, never Mac private keys. Termination finishes before its caller retries.
"""
import base64
import json
from pathlib import Path
import subprocess
import sys


class HTTPUnavailable(Exception):pass


def exchange(url,method,headers,body,*,deadline=35):
    request={'url':url,'method':method,'headers':headers,'body':base64.b64encode(body).decode()}
    try:
        result=subprocess.run([sys.executable,str(Path(__file__).resolve())],input=json.dumps(request).encode(),
            capture_output=True,timeout=deadline,env={})
        if result.returncode or result.stderr:raise HTTPUnavailable()
        response=json.loads(result.stdout)
        if set(response)!={'status','body','date'}:raise HTTPUnavailable()
        return response['status'],base64.b64decode(response['body'],validate=True),response['date']
    except (OSError,ValueError,RecursionError,subprocess.TimeoutExpired):raise HTTPUnavailable() from None


def main():
    import urllib.request
    import urllib.error
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self,*args,**kwargs):return None
    obj=json.loads(sys.stdin.buffer.read(2*1024*1024+1))
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    request=urllib.request.Request(obj['url'],method=obj['method'],headers=obj['headers'],
        data=base64.b64decode(obj['body'],validate=True) if obj['method']!='GET' else None)
    try:
        with opener.open(request,timeout=35) as response:
            raw=response.read(2*1024*1024+1)
            if len(raw)>2*1024*1024:raise ValueError()
            value={'status':response.status,'body':base64.b64encode(raw).decode(),'date':response.headers.get('Date')}
    except urllib.error.HTTPError as error:
        with error:
            raw=b''
            if (error.code==404 and obj['method']=='POST'
                    and request.selector=='/relay/v1/admin/pairings/revoke'
                    and error.headers.get_content_type()=='application/json'):
                raw=error.read(8193)
            value={'status':error.code,'body':base64.b64encode(raw).decode(),'date':None}
    sys.stdout.write(json.dumps(value))


if __name__=='__main__':
    try:main()
    except Exception:sys.exit(1)
