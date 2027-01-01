"""Serve only successful links independently verified against the original public feeds."""
import gzip, json, re, threading, time, hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import radar_api as radar

def encode(obj):
    return json.dumps(obj,separators=(',',':')).encode()

def compile_report(report,paths,cache):
    rows={r['ID']:r for r in report['Best']}
    allowed={}
    changed=rows.keys()-cache.get("seen",set())
    for path in paths:
        try:
            s=path.stat()
            tag=s.st_ino,s.st_mtime_ns,s.st_size
            old=cache.get(path)
            if old and old[0]==tag:
                if not any(bytes.fromhex(k[:16]) in old[3] for k in changed):
                    allowed.update({k:v for k,v in old[2].items() if k in rows})
                    continue
            obj=radar.load(path,16<<20)
            block=b''.join(bytes.fromhex(i[:16]) for i in obj if radar.ID.fullmatch(i))
            found={}
            for k in rows.keys() & obj.keys():
                link=obj[k]
                if (isinstance(link,str) and len(link)<=16384 and link.startswith(rows[k]['Protocol']+'://')
                    and radar.key(link.partition('#')[0])==k and not any(x in link for x in '\r\n\0')):
                    found[k]=link
            del obj
            cache[path]=(tag,set(found),found,block)
            allowed.update(found)
        except (OSError,ValueError,TypeError,AttributeError):
            cache.pop(path,None)
    cache["seen"]=set(rows)
    report['Best']=[r for r in rows.values() if r['ID'] in allowed]
    report['Sources']=radar.feeds()
    raw=encode(report)
    if len(raw)>4<<20:
        raise ValueError('oversize')
    return report['Timestamp'],'"'+hashlib.sha256(raw).hexdigest()+'"',gzip.compress(raw,compresslevel=3,mtime=0),allowed

def update(server):
    paths=radar.Index().paths
    cache={}
    while True:
        try:
            rep=radar.snapshot()
            if not server.report or server.report[0]!=rep['Timestamp']:
                server.report=compile_report(rep,paths,cache)
        except (OSError,ValueError,TypeError,KeyError):
            pass
        time.sleep(4)

class Public(ThreadingHTTPServer):
    report=None
    slots=threading.BoundedSemaphore(6)
    def process_request(self,request,addr):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        request.settimeout(5)
        super().process_request(request,addr)
    def process_request_thread(self,request,addr):
        try:
            super().process_request_thread(request,addr)
        finally:
            self.slots.release()
    def handle_error(self,*args): pass

class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def send(self,status,data=b'',tag=None):
        self.send_response(status)
        self.send_header('Content-Type','application/json')
        self.send_header('Cache-Control','public, max-age=6' if tag else 'no-store')
        if tag:
            self.send_header('ETag',tag)
            if data: self.send_header('Content-Encoding','gzip')
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def handle_api(self):
        rec=self.server.report
        if not rec or not -30<=time.time()-rec[0]<=180:
            return self.send(503)
        _,tag,body,links=rec
        if (self.command,self.path)==('GET','/v1/best'):
            if self.headers.get('If-None-Match')==tag:
                return self.send(304,tag=tag)
            return self.send(200,body,tag)
        if (self.command,self.path)!=('POST','/v1/links'):
            return self.send(404)
        try:
            n=int(self.headers.get('Content-Length','0'))
            if not 1<=n<=1024 or self.headers.get('Transfer-Encoding'):
                return self.send(400)
            ids=json.loads(self.rfile.read(n))
            if not isinstance(ids,list) or not 1<=len(ids)<=12 or not all(isinstance(i,str) and radar.ID.fullmatch(i) for i in ids):
                return self.send(400)
            return self.send(200,encode({i:links[i] for i in ids if i in links}))
        except (ValueError,TypeError):
            return self.send(400)
    do_POST=do_GET=handle_api

if __name__=='__main__':
    with Public(('127.0.0.1',18443),Handler) as srv:
        threading.Thread(target=update,args=(srv,),daemon=True).start()
        srv.serve_forever()
