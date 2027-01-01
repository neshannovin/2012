"""Read-only bridge for Sohrabi Radar Preview 1. Python 3.12, stdlib only."""
# SPDX-License-Identifier: GPL-3.0-or-later
import collections
import hashlib
import hmac
import json
import os
import re
import ssl
import sys
import threading
import time
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DATA = Path('/var/lib/sohrabi-radar')
CATALOG = Path('/etc/sohrabi-radar/catalog.txt')
ORIGINAL = '365a055cfbe1f45caa66d9562e00f0a69e8f0ecb88b7189c316d83f77aa2d575'
ID = re.compile('[0-9a-f]{32}')
ALLOWED = {'vmess','vless','ss','ssr','trojan','socks','tuic','hysteria','hysteria2','wireguard','anytls'}
def key(text):
    return hashlib.sha256(text.encode()).hexdigest()[:32]

def load(path, maximum):
    if path.is_symlink() or path.stat().st_size > maximum:
        raise ValueError()
    return json.loads(path.read_bytes())

def feeds():
    # Preview 1 writes Sources first. Avoid loading the large per-route Stats map.
    from urllib.parse import urlsplit
    try:
        with (DATA/'state').open('rb') as f:
            head = f.read(512*1024).split(b',"Stats":',1)[0]
        if not head.startswith(b'{"Sources":'):
            return []
        info = json.loads(head+b'}')['Sources']
        rows = []
        for url in CATALOG.read_text().splitlines():
            entry = info.get(key(url))
            if not entry:
                continue
            u = urlsplit(url)
            host = u.hostname
            if host == 'raw.githubusercontent.com':
                host = '/'.join([host]+u.path.strip('/').split('/')[:2])
            rows.append(dict(Host=host,OK=int(entry['OK']),Fails=int(entry['Fails']),Count=int(entry['Count'])))
        return rows
    except (OSError,ValueError,KeyError,TypeError,AttributeError):
        return []

def snapshot():
    data = load(DATA/'results.json', 5<<20)
    now = int(time.time())
    if data.get('Version') != 1 or not -30 <= now-data['Timestamp'] <= 180:
        raise ValueError()
    fields = ('Timestamp','Feeds','FreshFeeds','FailingFeeds','Pending','Total','Overflow','Failed','Expired','LimitedFeeds')
    result = {k:int(data.get(k,0)) for k in fields}
    result['Best'] = [r for r in data['Best'] if r['Protocol'] in ALLOWED and
                      ID.fullmatch(r['ID']) and 0 <= now-r['Measured'] <= 3600]
    return result

class Index:
    """Index only the public catalog. Never serve private feeds, manual links or arbitrary files."""
    def __init__(self):
        raw = CATALOG.read_bytes()
        if hashlib.sha256(raw).hexdigest()!=ORIGINAL:
            raise ValueError('Catalog checksum mismatch')
        self.paths = [DATA/('feed-'+key(url)) for url in raw.decode().splitlines()]
        self.index = {}
        self.lock = threading.Lock()
        self.ready = False

    def refresh(self):
        # Concatenated fixed-length ID prefixes, at most 8 bytes per feed record.
        for path in self.paths:
            try:
                st = path.stat()
                tag = st.st_ino,st.st_mtime_ns,st.st_size
                if self.index.get(path,(None,))[0] == tag:
                    continue
                values = load(path,16<<20)
                block = b''.join(bytes.fromhex(k[:16]) for k in values if ID.fullmatch(k))
                del values
                with self.lock:
                    self.index[path] = tag,block
                time.sleep(.05)
            except (OSError,ValueError,TypeError):
                with self.lock:
                    self.index.pop(path,None)
        self.ready = True

    def loop(self):
        while True:
            self.refresh()
            time.sleep(15)

    def get(self, ids, rows):
        if not self.ready:
            return None
        wanted = {i:bytes.fromhex(i[:16]) for i in ids if i in rows}
        with self.lock:
            refs = list(self.index.items())
        output = {}
        for path,(_,block) in refs:
            hits = [i for i,k in wanted.items() if k in block]
            if not hits:
                continue
            try:
                feed = load(path,16<<20)
                for i in hits:
                    raw = feed.get(i,'')
                    if (isinstance(raw,str) and 0<len(raw)<=16384 and
                        key(raw.partition('#')[0])==i and
                        raw.startswith(rows[i]['Protocol']+'://') and
                        not any(c in raw for c in '\r\n\0')):
                        output[i]=raw
                        wanted.pop(i)
                del feed
            except (ValueError,TypeError,OSError):
                continue
            if not wanted:
                break
        return output

class Handler(BaseHTTPRequestHandler):
    server_version='Radar'
    sys_version=''
    def log_message(self,*args):
        pass
    def reply(self,status,data=None,tag=None):
        body = b'' if data is None else json.dumps(data,separators=(',',':')).encode()
        self.send_response(status)
        self.send_header('Cache-Control','private, no-store')
        if tag:
            self.send_header('ETag',tag)
        self.send_header('Connection','close')
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)
    def handle_api(self):
        if not hmac.compare_digest(self.headers.get('Authorization','').encode(),self.server.auth):
            return self.reply(401)
        if self.headers.get('Transfer-Encoding'):
            return self.reply(400)
        if not self.server.gate.acquire(False):
            return self.reply(429)
        try:
            data=snapshot()
            if self.command=='GET' and self.path=='/v1/best':
                tag='"%d-%d"'%(data['Timestamp'],len(data['Best']))
                if self.headers.get('If-None-Match')==tag:
                    return self.reply(304,tag=tag)
                data['Sources']=feeds()
                return self.reply(200,data,tag)
            if self.command=='POST' and self.path=='/v1/links':
                size=int(self.headers.get('Content-Length','0'))
                if not 0<size<=1024:
                    return self.reply(400)
                ids=json.loads(self.rfile.read(size))
                if not isinstance(ids,list) or not 1<=len(ids)<=12 or not all(isinstance(i,str) and ID.fullmatch(i) for i in ids):
                    return self.reply(400)
                rows={row['ID']:row for row in data['Best']}
                out=self.server.index.get(ids,rows)
                return self.reply(503 if out is None else 200,out)
            self.reply(404)
        except (KeyError,OSError,ValueError,TypeError):
            self.reply(503)
        finally:
            self.server.gate.release()
    do_POST=do_GET=handle_api

class Server(ThreadingHTTPServer):
    daemon_threads=True
    request_queue_size=8
    slots=threading.BoundedSemaphore(4)
    gate=threading.Lock()
    attempts=collections.deque()
    def process_request(self,request,addr):
        now=time.monotonic()
        while self.attempts and self.attempts[0]<now-60:
            self.attempts.popleft()
        if len(self.attempts)>=60 or not self.slots.acquire(False):
            request.close()
            return
        self.attempts.append(now)
        super().process_request(request,addr)
    def process_request_thread(self,request,addr):
        try:
            request.settimeout(6)
            with self.ctx.wrap_socket(request,server_side=True) as tls:
                self.finish_request(tls,addr)
        except (OSError,ValueError):
            pass
        finally:
            request.close()
            self.slots.release()
    def handle_error(self,*args):
        pass

def serve():
    root=Path(os.environ['CREDENTIALS_DIRECTORY'])
    token=(root/'token').read_text().strip()
    if not re.fullmatch('[0-9a-f]{64}',token):
        sys.exit('Invalid token')
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version=ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(root/'cert',root/'key')
    with Server(('127.0.0.1',8443),Handler) as srv:
        srv.ctx=ctx
        srv.auth=('Bearer '+token).encode()
        srv.index=Index()
        threading.Thread(target=srv.index.loop,daemon=True).start()
        srv.serve_forever()
if __name__=='__main__':
    serve()
