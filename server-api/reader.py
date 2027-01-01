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
