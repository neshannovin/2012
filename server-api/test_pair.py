"""Local API and Dart integration test. Only loopback and synthetic records."""
import tempfile, ssl, hashlib, time, threading, subprocess, secrets, os, json
from pathlib import Path
import radar_api as api
root=Path(__file__).resolve().parent
with tempfile.TemporaryDirectory() as tmp:
    api.DATA=d=Path(tmp)
    api.CATALOG=root/'catalog.txt'
    subprocess.run(['openssl','req','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:prime256v1','-nodes','-days','1','-subj','/CN=Sohrabi Radar','-keyout',str(d/'key'),'-out',str(d/'cert')],check=True)
    cert=ssl.PEM_cert_to_DER_cert((d/'cert').read_text())
    token=secrets.token_hex(32)
    ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(d/'cert',d/'key')
    index=api.Index()
    link='trojan://sample@example.org:443#test'
    route=api.key(link.split('#')[0])
    index.paths[0].write_text(json.dumps({route:link}))
    index.refresh()
    stamp=int(time.time())
    feeds={api.key(u):dict(OK=stamp,Fails=0,Count=5) for u in api.CATALOG.read_text().splitlines()}
    (d/'state').write_text(json.dumps(dict(Sources=feeds, Stats={}),separators=(',',':')))
    assert len(api.feeds())==131
    row=dict(ID=route,Country='DE',Protocol='trojan',Measured=stamp,Score=34,LatencyMS=34,JitterMS=0,Reliability=100)
    (d/'results.json').write_text(json.dumps(dict(Version=1,Timestamp=stamp,Feeds=131,Best=[row,dict(row,Measured=stamp-3700)])))
    with api.Server(('127.0.0.1',8443),api.Handler) as srv:
        srv.ctx=ctx
        srv.index=index
        srv.auth=('Bearer '+token).encode()
        thread=threading.Thread(target=srv.serve_forever,daemon=True)
        thread.start()
        try:
            import sys
            helper=[sys.executable,'-B','-c','import reader,sys;reader.query(sys.argv[1])',str(d/'cert')]
            def call(**extra):
                proc=subprocess.run(helper,input=json.dumps(dict(token=token,**extra))+'\n',capture_output=True,text=True,cwd=root,env=dict(os.environ,SSH_ORIGINAL_COMMAND='radar-read'),check=True)
                return json.loads(proc.stdout)
            res=call()
            assert len(res['data']['Sources'])==131 and call(tag=res['tag'])['status']==304
            assert call(ids=[route])['data'][route]==link
            print('PASS restricted reader, 131 feeds, conditional refresh and link')
            env=dict(os.environ,RADAR_TEST_CODE='SR1|127.0.0.1|'+hashlib.sha256(cert).hexdigest()+'|'+token)
            subprocess.run(['dart','tool/check_radar.dart'],cwd=root.parent/'app',env=env,check=True,timeout=50)
        finally:
            srv.shutdown()
    index.paths[0].unlink()
    index.refresh()
    assert not index.get([route],{route:row})
    print('PASS removed feed')
