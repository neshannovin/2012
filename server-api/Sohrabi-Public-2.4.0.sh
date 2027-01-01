#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Run with sudo bash';exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
cat >public.py <<'RADAR_END'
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
cat >private-exit.sh <<'RADAR_END'
#!/bin/bash
# Optional. Dedicated web-only SSH identity, never distributed with the app.
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || exit 1
dir=/etc/sohrabi-exit
if [[ ${1:-} == --disable ]]; then
  systemctl disable --now sohrabi-exit-guard.service
  pkill -u sohrabiexit -x sshd || true
  pkill -u sohrabiexit -x sshd-session || true
  exit
fi
host=${1:-}
port=${2:-22}
[[ $host =~ ^[a-zA-Z0-9.-]+$ && $port =~ ^[0-9]{1,5}$ ]] && ((port>0 && port<=65535)) || { echo 'Supply public host and SSH port'; exit 1; }
systemctl is-active --quiet ssh.service
command -v nft >/dev/null
/usr/sbin/sshd -t
test -s /etc/ssh/ssh_host_ed25519_key.pub
install -d -m 700 "$dir"
if ! id sohrabiexit &>/dev/null; then
  useradd --system --user-group --no-create-home --home-dir /var/empty/sohrabiexit --shell /usr/sbin/nologin -p '*' sohrabiexit
  touch "$dir/owned"
fi
[[ -f "$dir/owned" && $(getent passwd sohrabiexit|cut -d: -f7) == /usr/sbin/nologin ]] || exit 1
uid=$(id -u sohrabiexit)
cat > "$dir/rules" <<RULES
table inet sohrabi_exit {
 chain guard {
   type filter hook output priority filter; policy accept;
   meta skuid != $uid return
   ct direction reply return
   ip daddr 127.0.0.53 udp dport 53 return
   fib daddr type local reject
   meta nfproto ipv6 reject
   ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } reject
   tcp dport { 80, 443 } return
   reject
 }
}
RULES
nft -c -f "$dir/rules" 2>/dev/null || {
  nft list table inet sohrabi_exit >/dev/null
  sed 's/table inet sohrabi_exit {/table inet sohrabi_check {/' "$dir/rules" | nft -c -f -
}
if [[ ! -s "$dir/client" || ${3:-} == --rotate ]]; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C sohrabi-private -f "$work/client"
  install -m 600 "$work/client" "$dir/client"
fi
echo "restrict,port-forwarding,command=\"/usr/sbin/nologin\" $(ssh-keygen -y -f "$dir/client")" > "$dir/key"
cat >/etc/systemd/system/sohrabi-exit-guard.service <<'UNIT'
[Unit]
Description=Private SSH exit destination limits
After=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
RuntimeDirectory=sohrabi-exit
RuntimeDirectoryMode=0755
ExecStartPre=-/usr/sbin/nft delete table inet sohrabi_exit
ExecStart=/usr/sbin/nft -f /etc/sohrabi-exit/rules
ExecStartPost=/usr/bin/install -m 644 /etc/sohrabi-exit/key /run/sohrabi-exit/authorized_keys
ExecStop=/usr/bin/rm -f /run/sohrabi-exit/authorized_keys
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-exit-guard.service
config=/etc/ssh/sshd_config
candidate=$(mktemp "$dir/check.XXXXXX")
cp "$config" "$candidate"
if ! grep -q '^# Sohrabi private exit 2.4$' "$config"; then
cat >>"$candidate" <<'CONF'

# Sohrabi private exit 2.4
Match User sohrabiexit
    AuthorizedKeysFile /run/sohrabi-exit/authorized_keys
    AuthenticationMethods publickey
    AllowTcpForwarding local
    PermitOpen *:80 *:443
    PermitListen none
    AllowStreamLocalForwarding no
    PermitTTY no
    AllowAgentForwarding no
    PermitTunnel no
    PermitUserRC no
    X11Forwarding no
    MaxSessions 0
    ForceCommand /usr/sbin/nologin
CONF
fi
/usr/sbin/sshd -t -f "$candidate"
settings=$(/usr/sbin/sshd -T -f "$candidate" -C user=sohrabiexit,host=localhost,addr=127.0.0.1)
for option in 'allowtcpforwarding local' 'maxsessions 0' 'permitopen *:80 *:443' 'authorizedkeysfile /run/sohrabi-exit/authorized_keys' 'allowstreamlocalforwarding no'; do
  grep -Fxq "$option" <<<"$settings" || { echo "SSH policy mismatch: $option";exit 1; }
done
if ! cmp -s "$candidate" "$config"; then
  cp -p "$config" "$dir/before"
  cat "$candidate" > "$config"
  if ! /usr/sbin/sshd -t || ! systemctl reload ssh.service; then
    cat "$dir/before" > "$config"
    systemctl reload ssh.service
    exit 1
  fi
fi
rm -f "$candidate"
systemctl daemon-reload
systemctl enable sohrabi-exit-guard.service
systemctl restart sohrabi-exit-guard.service
pin=$(awk '{print $2}' /etc/ssh/ssh_host_ed25519_key.pub | tr '+/' '-_' | tr -d '=')
secret=$(base64 -w0 "$dir/client" | tr '+/' '-_' | tr -d '=')
pass="sohrabissh://$host:$port?pin=$pin&key=$secret"
echo 'PRIVATE ONLY - do not share, commit or screenshot'
echo "$pass"
if command -v qrencode >/dev/null; then printf '%s' "$pass" | qrencode -t ANSIUTF8; fi
RADAR_END
install -m 700 private-exit.sh /usr/local/sbin/sohrabi-private
#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || exit 1
systemctl is-active --quiet sohrabi-radar
/opt/sohrabi-radar/budget-check
echo '365a055cfbe1f45caa66d9562e00f0a69e8f0ecb88b7189c316d83f77aa2d575  /etc/sohrabi-radar/catalog.txt' | sha256sum -c -
if [[ ${1:-} != --origin ]] && ! command -v cloudflared >/dev/null; then
  apt-get update -qq
  apt-get install -y --no-install-recommends cloudflared
fi
install -d -m 755 /opt/sohrabi-public
install -m 644 public.py radar_api.py /opt/sohrabi-public/
cat >/etc/systemd/system/sohrabi-public.service <<'UNIT'
[Unit]
Description=Sohrabi public results only
After=sohrabi-radar.service
[Service]
User=sohrabiradar
Group=sohrabiradar
Slice=sohrabiradar.slice
ExecStartPre=/opt/sohrabi-radar/budget-check
ExecStart=/usr/bin/python3 -EBs /opt/sohrabi-public/public.py
Restart=on-failure
RestartSec=20
CPUQuota=5%
MemoryMax=96M
MemorySwapMax=0
TasksMax=10
Nice=15
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
CapabilityBoundingSet=
InaccessiblePaths=-/etc/sohrabi-api
RestrictAddressFamilies=AF_INET AF_UNIX
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-public.service
systemctl daemon-reload
systemctl enable sohrabi-public
systemctl restart sohrabi-public
ready=0
for i in {1..90}; do
  if curl -fs --max-time 3 --compressed http://127.0.0.1:18443/v1/best | python3 -c 'import json,sys;d=json.load(sys.stdin); print("PUBLIC OK | feeds:",len(d["Sources"]),"| routes:",len(d["Best"]))' 2>/dev/null; then ready=1;break; fi
  sleep 2
done
[[ $ready == 1 ]] || { echo 'No fresh report. Check sudo sohrabi-report --status and retry.';exit 1; }
if [[ ${1:-} == --origin ]]; then
  systemctl disable --now sohrabi-preview.service 2>/dev/null || true
  echo 'Use your stable HTTPS tunnel to http://127.0.0.1:18443'
  exit 0
fi
cat >/etc/systemd/system/sohrabi-preview.service <<UNIT
[Unit]
Description=Sohrabi preview HTTPS
After=network-online.target sohrabi-public.service
[Service]
DynamicUser=yes
Slice=sohrabiradar.slice
Environment=GOMAXPROCS=1 GOMEMLIMIT=56MiB
ExecStart=$(command -v cloudflared) tunnel --no-autoupdate --url http://127.0.0.1:18443
Restart=always
RestartSec=20
CPUQuota=6%
MemoryMax=90M
MemorySwapMax=0
TasksMax=18
ProtectHome=yes
NoNewPrivileges=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-preview.service
cat >/usr/local/sbin/sohrabi-host <<'HOST'
#!/bin/bash
set -euo pipefail
id=$(systemctl show -p InvocationID --value sohrabi-preview)
[[ -n $id ]]
journalctl "_SYSTEMD_INVOCATION_ID=$id" -o cat --no-pager | grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1 | cut -d/ -f3
HOST
chmod 755 /usr/local/sbin/sohrabi-host
systemctl daemon-reload
systemctl enable --now sohrabi-preview
for i in {1..50}; do
  host=$(/usr/local/sbin/sohrabi-host || true)
  if [[ -n $host ]] && curl -fs --compressed --max-time 7 "https://$host/v1/best" | python3 -c 'import sys,json;assert "Best" in json.load(sys.stdin)' 2>/dev/null; then
    echo "HTTPS OK | server-url.txt"
    echo "$host"
    exit 0
  fi
  sleep 2
done
echo 'HTTPS not verified. Check sudo journalctl -u sohrabi-preview -n 20'
exit 1
