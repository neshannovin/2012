"""Offline public API isolation and cache regression tests."""
import tempfile,json,threading,time,http.client,gzip
from pathlib import Path
import radar_api as r
from public import Public,Handler,compile_report

with tempfile.TemporaryDirectory() as d:
    r.CATALOG=Path(__file__).resolve().parent/'catalog.txt'
    r.DATA=Path(d)
    paths=r.Index().paths
    link='trojan://fixture@example.org:443'
    i=r.key(link)
    secret='trojan://private@example.org:443'
    j=r.key(secret)
    now=int(time.time())
    def report():
        return dict(Timestamp=now,Best=[dict(ID=n,Protocol='trojan') for n in (i,j)])
    (r.DATA/'feed-private').write_text(json.dumps({j:secret}))
    paths[0].write_text(json.dumps({i:link}))
    cache={}
    with Public(('127.0.0.1',0),Handler) as server:
        server.report=compile_report(report(),paths,cache)
        threading.Thread(target=server.serve_forever,daemon=True).start()
        def call(method,path,body=None,headers={}):
            c=http.client.HTTPConnection(*server.server_address,timeout=4)
            c.request(method,path,body,headers)
            res=c.getresponse()
            return res.status,res.read()
        status,data=call('GET','/v1/best')
        body=gzip.decompress(data)
        assert status==200 and len(json.loads(body)['Best'])==1 and b'trojan://' not in body and j.encode() not in body
        assert call('GET','/v1/best',headers={'If-None-Match':server.report[1]})[0]==304
        assert json.loads(call('POST','/v1/links',json.dumps([i,j]))[1])=={i:link}
        assert call('POST','/v1/links',json.dumps([i]*13))[0]==400
        assert call('GET','/state')[0]==404
        paths[0].unlink()
        server.report=compile_report(report(),paths,cache)
        assert call('POST','/v1/links',json.dumps([i]))[1]==b'{}'
        server.report=(now-181,*server.report[1:])
        assert call('GET','/v1/best')[0]==503
        server.shutdown()
        print('PASS public read, conditional requests, catalog isolation, removal, expiry and batch limits')
