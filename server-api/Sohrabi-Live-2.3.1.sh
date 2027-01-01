#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Use sudo bash'; exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
cat >reader.py <<'RADAR_END'
"""Only allowed command for the restricted read-only app key."""
import http.client, json, os, re, signal, ssl, sys

def query(cert='/opt/sohrabi-radar/view.crt'):
    signal.alarm(17)
    if os.environ.get('SSH_ORIGINAL_COMMAND') != 'radar-read':
        raise ValueError()
    obj=json.loads(sys.stdin.buffer.readline(2048))
    token=obj['token']
    if not re.fullmatch('[a-f0-9]{64}',token):
        raise ValueError()
    ctx=ssl.create_default_context(cafile=cert)
    ctx.check_hostname=False
    c=http.client.HTTPSConnection('127.0.0.1',8443,context=ctx,timeout=13)
    c.connect()
    with open(cert) as f:
        if c.sock.getpeercert(binary_form=True)!=ssl.PEM_cert_to_DER_cert(f.read()):
            raise ValueError()
    headers={'Authorization':'Bearer '+token}
    ids=obj.get('ids')
    if ids is None:
        tag=obj.get('tag')
        if tag and re.fullmatch('"[0-9]+-[0-9]+"',tag):
            headers['If-None-Match']=tag
        c.request('GET','/v1/best',headers=headers)
    elif isinstance(ids,list) and 1<=len(ids)<=12 and all(re.fullmatch('[a-f0-9]{32}',v) for v in ids):
        c.request('POST','/v1/links',json.dumps(ids),headers)
    else:
        raise ValueError()
    r=c.getresponse()
    data=json.loads(r.read(5<<20)) if r.status==200 else None
    print(json.dumps(dict(status=r.status,tag=r.getheader('ETag'),data=data),separators=(',',':')))

if __name__=='__main__':
    try:
        query()
    except Exception:
        sys.exit(1)
RADAR_END
cat >radar_api.py <<'RADAR_END'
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
RADAR_END
cat >view-pair.sh <<'RADAR_END'
#!/bin/bash
set -euo pipefail
[[ $EUID == 0 && ${1:-} =~ ^[a-zA-Z0-9.-]+$ && ${2:-22} =~ ^[0-9]{1,5}$ ]] || { echo 'sudo sohrabi-view HOST [PORT]'; exit 1; }
cd /etc/sohrabi-api
fp=$(ssh-keygen -E sha256 -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')
seed=$(python3 - <<'PY'
import base64,struct,pathlib
def field(buf):
    size=struct.unpack('>I',buf[:4])[0]
    return buf[4:4+size],buf[4+size:]
raw=base64.b64decode(''.join(pathlib.Path('view').read_text().splitlines()[1:-1]))
assert raw.startswith(b'openssh-key-v1\0')
buf=raw[15:]
for _ in range(3): _,buf=field(buf)
pub,buf=field(buf[4:])
priv,_=field(buf)
kind,rest=field(priv[8:])
public,rest=field(rest)
secret,_=field(rest)
assert kind==b'ssh-ed25519' and len(secret)==64 and secret[32:]==public
print(secret[:32].hex())
PY
)
code="SR2|$1|${2:-22}|$fp|$seed|$(cat token)"
echo 'PRIVATE - APP ONLY'
echo "$code"
if command -v qrencode >/dev/null; then printf '%s' "$code" | qrencode -t ANSIUTF8; fi
RADAR_END
#!/bin/bash
set -euo pipefail
umask 077
host=${1:-}
port=${2:-22}
[[ $host =~ ^[a-zA-Z0-9.-]+$ && $port =~ ^[0-9]{1,5}$ ]] && ((port>0 && port<=65535)) || { echo 'Usage: sudo bash Sohrabi-Live-2.3.1.sh PUBLIC_IP [SSH_PORT] [--rotate]'; exit 1; }
systemctl is-active --quiet sohrabi-radar
systemctl is-active --quiet sohrabi-api
/opt/sohrabi-radar/budget-check
test -s /etc/ssh/ssh_host_ed25519_key.pub
d=/etc/sohrabi-api
home=/var/lib/sohrabi-view
test -s "$d/token"
test -s "$d/cert"
if ! id sohrabiview >/dev/null 2>&1; then
  test ! -e "$home"
  useradd --system --user-group --no-create-home -d "$home" -s /bin/sh -p '*' sohrabiview
fi
[[ $(getent passwd sohrabiview | cut -d: -f6) == "$home" ]]
install -d -m 755 -o root -g root "$home" "$home/.ssh"
if [[ ! -s "$d/view" || ${3:-} == --rotate ]]; then
  ssh-keygen -q -t ed25519 -N '' -C radar-reader -f "$work/new"
  install -m 600 "$work/new" "$d/view"
fi
echo "restrict,command=\"/usr/bin/python3 -IB /opt/sohrabi-radar/reader.py\" $(ssh-keygen -y -f "$d/view")" > "$work/auth"
install -m 644 "$work/auth" "$home/.ssh/authorized_keys"
install -m 644 "$d/cert" /opt/sohrabi-radar/view.crt
install -m 644 reader.py /opt/sohrabi-radar/reader.py
install -m 755 view-pair.sh /usr/local/sbin/sohrabi-view
api=/opt/sohrabi-radar/radar_api.py
cp "$api" "$work/old"
install -m 644 radar_api.py "$api"
systemctl restart sohrabi-api
sleep 2
if ! systemctl is-active --quiet sohrabi-api; then
  install -m 644 "$work/old" "$api"
  systemctl restart sohrabi-api
  echo 'API upgrade failed. Previous version restored.'
  exit 1
fi
awk '{print "live-local",$1,$2}' /etc/ssh/ssh_host_ed25519_key.pub > "$work/known"
printf '{"token":"%s"}\n' "$(cat "$d/token")" |
ssh -T -F /dev/null -p "$port" -o ConnectTimeout=8 -o BatchMode=yes -o IdentitiesOnly=yes -o HostKeyAlias=live-local -o HostKeyAlgorithms=ssh-ed25519 -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$work/known" -i "$d/view" sohrabiview@127.0.0.1 radar-read |
python3 -c 'import sys,json
r=json.load(sys.stdin)
if r["status"]!=200: raise SystemExit("API status "+str(r["status"]))
d=r["data"]
print("LIVE OK | feeds",len(d["Sources"]),"| verified",len(d["Best"]),"| pending",d["Pending"])'
/usr/local/sbin/sohrabi-view "$host" "$port"
