"""Ubuntu 24.04 amd64. Run as root from the extracted release."""
import base64, getpass, hashlib, ipaddress, json, os, pwd, re, secrets, socket
import subprocess, sys, time, urllib.request, urllib.error
from pathlib import Path
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None

def call(token, path, data=None, method=None):
    req = urllib.request.Request('https://api.cloudflare.com/client/v4'+path,
        None if data is None else json.dumps(data).encode(),
        {'Authorization':'Bearer '+token,'Content-Type':'application/json'},method=method)
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect()).open(req,timeout=18) as resp:
            env=json.loads(resp.read(1048576))
    except (OSError,ValueError) as err:
        sys.exit('Cloudflare request failed. Check network and token permissions. HTTP '+str(getattr(err,'code','?')))
    if not env.get('success') or env.get('result_info',{}).get('total_pages',1)>1:
        sys.exit('Use a token limited to ONE active full zone.')
    return env['result']

def wrap(token,zone,ip,key):
    nonce=os.urandom(12)
    box=AESGCM(hashlib.sha256(b'sohrabi-dns-v1:'+token.encode()).digest())
    return 'sohrabi1:'+base64.b64encode(nonce+box.encrypt(nonce,key.encode(),(zone+'|'+ip).encode())).decode()

def run(*args):
    subprocess.run(args,check=True)

def main():
    if os.geteuid() or len(sys.argv) not in (1,2,3) or not sys.stdin.isatty():
        sys.exit('sudo python3 setup.py PUBLIC_IPV4 [LOCAL_IPV4]')
    os.umask(0o077)
    if len(sys.argv)==1:
        try:
            with urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect()).open('https://1.1.1.1/cdn-cgi/trace',timeout=8) as res:
                trace=dict(x.split('=',1) for x in res.read(4096).decode().splitlines() if '=' in x)
                ip=str(ipaddress.IPv4Address(trace['ip']))
        except (OSError, ValueError, KeyError):
            sys.exit('Cannot infer public IPv4. Run sudo python3 setup.py PUBLIC_IPV4')
    else:
        ip=str(ipaddress.IPv4Address(sys.argv[1]))
    if not ipaddress.ip_address(ip).is_global or ipaddress.ip_address(ip).is_multicast:
        sys.exit('A public IPv4 address is required')
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
        sock.connect(('1.1.1.1',53))
        local=str(ipaddress.IPv4Address(sys.argv[2])) if len(sys.argv)==3 else sock.getsockname()[0]
    if ipaddress.ip_address(local).is_loopback or ipaddress.ip_address(local).is_unspecified:
        sys.exit('Invalid binding address')
    token=getpass.getpass('Cloudflare API Token (hidden): ').strip()
    if not re.fullmatch('[A-Za-z0-9._-]{24,512}',token):
        sys.exit('Invalid API Token')
    zones=call(token,'/zones?status=active&per_page=50')
    if len(zones)!=1 or zones[0]['type']!='full':
        sys.exit('Limit token to ONE active full zone.')
    zone,name=zones[0]['id'],zones[0]['name']
    if not re.fullmatch('[a-z0-9.-]+',name) or not re.fullmatch('[0-9a-f]{32}',zone):
        sys.exit('Invalid zone')
    host,domain='sdns.'+name,'v.'+name
    base='/zones/'+zone+'/dns_records'
    a=call(token,base+'?name='+host)
    ns=call(token,base+'?name='+domain)
    if ns and (len(ns)!=1 or ns[0]['type']!='NS' or ns[0]['content'].rstrip('.')!=host):
        sys.exit('Conflict at '+domain)
    root=Path('/etc/sohrabi-dns')
    keyfile=root/'encrypt_key.txt'
    owner=root/'zone'
    if owner.exists() and owner.read_text()!=zone:
        sys.exit('This installation belongs to a different zone')
    if a and (len(a)!=1 or a[0]['type']!='A' or a[0]['content']!=ip or a[0].get('proxied')
              or not (a[0].get('comment') or '').startswith('sohrabi1:') or not keyfile.exists() or not owner.exists()):
        sys.exit('Conflict at '+host)
    if input(f'Publish {host} -> {ip}, delegate {domain}, listen on {local}:53/udp? Type YES: ')!='YES':
        sys.exit('Cancelled')
    user='sohrabidns'
    try:
        pwd.getpwnam(user)
    except KeyError:
        run('useradd','--system','--user-group','--no-create-home','--shell','/usr/sbin/nologin',user)
    run('install','-d','-m','0750','-g',user,str(root))
    owner.write_text(zone)
    if not keyfile.exists():
        keyfile.write_text(secrets.token_hex(16))
    key=keyfile.read_text().strip()
    if not re.fullmatch('[0-9a-f]{32}',key):
        sys.exit('Invalid local key')
    src=Path(__file__).resolve().parent
    config=(src/'server_config.toml.simple').read_text()
    for k,v in dict(DOMAIN=[domain],UDP_HOST=local,UDP_PORT=53,UDP_READERS=1,DNS_REQUEST_WORKERS=2,
            MAX_CONCURRENT_REQUESTS=512,SOCKET_BUFFER_SIZE=1048576,DEFERRED_SESSION_WORKERS=2,
            DEFERRED_SESSION_QUEUE_LIMIT=512,DNS_CACHE_MAX_RECORDS=2048,DATA_ENCRYPTION_METHOD=5,
            ENCRYPTION_KEY_FILE=str(keyfile)).items():
        config,n=re.subn('^'+k+r'\s*=.*$',k+' = '+json.dumps(v),config,flags=re.M)
        if n!=1: sys.exit('Unexpected template: '+k)
    cfg=root/'server_config.toml'
    cfg.write_text(config)
    for f in (cfg,keyfile):
        os.chown(f,0,pwd.getpwnam(user).pw_gid)
        f.chmod(0o640)
    run('install','-m','0755',str(src/'sohrabi-dns'),'/usr/local/bin/sohrabi-dns.new')
    os.replace('/usr/local/bin/sohrabi-dns.new','/usr/local/bin/sohrabi-dns')
    unit=Path('/etc/systemd/system/sohrabi-dns.service')
    budget='Slice=sohrabiradar.slice' if (unit.parent/'sohrabiradar.slice').exists() else ''
    unit.write_text(f"""[Unit]
Description=Sohrabi DNS
After=network-online.target
Wants=network-online.target
[Service]
{budget}
User=sohrabidns
Group=sohrabidns
StateDirectory=sohrabi-dns
WorkingDirectory=/var/lib/sohrabi-dns
ExecStart=/usr/local/bin/sohrabi-dns -config /etc/sohrabi-dns/server_config.toml -nowait
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
UMask=0077
IPAddressDeny=localhost link-local 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7
CPUQuota=24%
MemoryHigh=128M
MemoryMax=192M
MemorySwapMax=0
TasksMax=64
Restart=on-failure
RestartSec=10
[Install]
WantedBy=multi-user.target
""")
    unit.chmod(0o644)
    run('systemctl','daemon-reload')
    run('systemctl','restart',unit.name)
    time.sleep(2)
    run('systemctl','is-active','--quiet',unit.name)
    pid=subprocess.check_output(['systemctl','show','-p','MainPID','--value',unit.name],text=True).strip()
    sockets=subprocess.check_output(['ss','-Hlunp'],text=True)
    if not any(local+':53 ' in line and 'pid='+pid+',' in line for line in sockets.splitlines()):
        sys.exit('UDP listener unavailable. Check journalctl -u sohrabi-dns')
    run('systemctl','enable',unit.name)
    comment=wrap(token,zone,ip,key)
    if a:
        call(token,base+'/'+a[0]['id'],dict(comment=comment),'PATCH')
    else:
        call(token,base,dict(type='A',name=host,content=ip,ttl=1,proxied=False,comment=comment))
    if not ns:
        call(token,base,dict(type='NS',name=domain,content=host,ttl=1))
    print('Ready locally:',domain,'Check public UDP 53 reachability, then use the same token in Profiles > DNS.')
if __name__=='__main__':
    main()
