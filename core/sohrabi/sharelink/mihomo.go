// SPDX-License-Identifier: GPL-3.0-or-later
package sharelink

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
)

func usesMihomo(kind string) bool {
	switch kind {
	case "ssr", "tuic", "hysteria", "hysteria2", "anytls":
		return true
	}
	return false
}

func parseSSR(n Node, body string) (Node, error) {
	bad := errors.New("invalid SSR link")
	raw,tag,_ := strings.Cut(body,"#")
	b,e := decode64(raw)
	if e != nil { b,e=decode64(strings.TrimSuffix(raw,"/")) }
	if e != nil{return Node{},bad}
	main,query,_ := strings.Cut(string(b),"/?")
	parts := strings.Split(strings.TrimSuffix(main,"/"),":")
	i := len(parts)-5
	if i<1{return Node{},bad}
	port,e := strconv.Atoi(parts[i])
	if e != nil||port<1||port>65535{return Node{},bad}
	host := strings.Trim(strings.Join(parts[:i],":"),"[]")
	if endpoint(&n,&url.URL{Host:net.JoinHostPort(host,parts[i])},0) != nil{return Node{},bad}
	n.Method=parts[i+2]
	n.Query["protocol"]=parts[i+1]
	n.Query["obfs"]=parts[i+3]
	q,_ := url.ParseQuery(query)
	for k,v := range map[string]string{"password":parts[i+4],"remarks":q.Get("remarks"),"protoparam":q.Get("protoparam"),"obfsparam":q.Get("obfsparam")}{
		if v=="" { continue }
		decoded,err := decode64(strings.ReplaceAll(v," ","+"))
		if err != nil {
			if k=="remarks" { continue }
			return Node{},bad
		}
		switch k {
		case "password":
			n.Password=string(decoded)
		case "remarks":
			n.Name=string(decoded)
		default:
			n.Query[k]=string(decoded)
		}
	}
	if n.Password==""||n.Method==""{return Node{},bad}
	label,_ := url.PathUnescape(tag)
	n.Name=first(label,n.Name,n.Host)
	return n,nil
}

func extendedLink(m map[string]any, s linkSpec) string {
	s.kind=gs(m,"type")
	q := s.q
	delete(q,"security")
	password := gs(m,"password")
	if s.kind=="ssr"{
		enc := func(v string)string{return base64.RawURLEncoding.EncodeToString([]byte(v))}
		opts := url.Values{"remarks":{enc(s.name)},"obfsparam":{enc(first(gs(m,"obfs-param"),gs(m,"obfs_param")))},"protoparam":{enc(first(gs(m,"protocol-param"),gs(m,"protocol_param")))}}
		return "ssr://"+enc(strings.Join([]string{s.host,strconv.Itoa(s.port),gs(m,"protocol"),first(gs(m,"cipher"),gs(m,"method")),gs(m,"obfs"),enc(password)},":")+"/?"+opts.Encode())
	}
	s.user=esc(password)
	switch s.kind{
	case "tuic":
		if id := gs(m,"uuid");id!=""{s.user=esc(id)+":"+esc(password)}else{s.user=esc(gs(m,"token"))}
		q["congestion_control"]=first(gs(m,"congestion-controller"),gs(m,"congestion_control"))
		q["udp_relay_mode"]=first(gs(m,"udp-relay-mode"),gs(m,"udp_relay_mode"))
	case "hysteria":
		q["auth"]=first(gs(m,"auth-str"),gs(m,"auth_str"),password)
		q["obfs"]=gs(m,"obfs")
	case "hysteria2","hy2":
		if ob := anyMap(m["obfs"]);ob != nil{q["obfs"]=gs(ob,"type");q["obfs-password"]=gs(ob,"password")}else{q["obfs"]=gs(m,"obfs");q["obfs-password"]=gs(m,"obfs-password")}
		q["mport"]=first(gs(m,"ports"),gs(m,"server_ports"))
	}
	for _,k := range []string{"up","down"}{q[k]=first(gs(m,k),gs(m,k+"_mbps"))}
	return s.String()
}

// Construct the entire child configuration locally. Never run subscription rules,
// controllers, listeners or provider paths supplied by a third party.
func nativeProxy(n Node) map[string]any {
	q := n.Query
	p := map[string]any{"name":"upstream","type":n.Kind,"server":n.Host,"port":n.Port,"password":n.Password,"udp":true}
	if n.Kind=="ssr"{
		p["cipher"]=n.Method
		p["protocol"]=q["protocol"]
		p["obfs"]=q["obfs"]
		p["protocol-param"]=q["protoparam"]
		p["obfs-param"]=q["obfsparam"]
		return p
	}
	p["sni"]=n.SNI
	p["skip-cert-verify"]=false
	if len(n.ALPN)>0{p["alpn"]=n.ALPN}
	switch n.Kind{
	case "tuic":
		if n.UUID==""{delete(p,"password");p["token"]=n.Password}else{p["uuid"]=n.UUID}
		if len(n.ALPN)==0{p["alpn"]=[]string{"h3"}}
		p["congestion-controller"]=first(q["congestion_control"],q["congestion-controller"],"cubic")
		p["udp-relay-mode"]=first(q["udp_relay_mode"],q["udp-relay-mode"],"native")
	case "hysteria":
		delete(p,"password")
		p["auth-str"]=n.Password
		p["up"]=first(q["up"],q["upmbps"],"10 Mbps")
		p["down"]=first(q["down"],q["downmbps"],"50 Mbps")
		p["obfs"]=q["obfs"]
	case "hysteria2":
		for _,k := range []string{"obfs","obfs-password","up","down"}{if q[k]!=""{p[k]=q[k]}}
		if ports := first(q["mport"],q["ports"]);ports!=""{p["ports"]=strings.ReplaceAll(ports,":","-")}
	}
	return p
}

func startMihomo(ctx context.Context, s *Session, n Node, dir string, v4 bool) (int, error) {
	binary := findBinary("mihomo",dir)
	if binary==""{return 0,errors.New("Mihomo executable missing")}
	port,err := freeSidecarPort(false)
	if err != nil{return 0,err}
	cfg,err := json.Marshal(map[string]any{
		"socks-port": port, "allow-lan": false, "bind-address": "127.0.0.1",
		"ipv6": !v4, "mode": "rule", "log-level": "silent",
		"profile": map[string]bool{"store-selected":false},
		"proxies": []any{nativeProxy(n)}, "rules": []string{"MATCH,upstream"},
	})
	if err != nil{return 0,err}
	if err = launchMihomo(ctx,s,binary,dir,cfg); err != nil { return 0, err }
    ready,cancel := context.WithTimeout(ctx,6*time.Second)
    defer cancel()
    return port,awaitSOCKS(ready,net.JoinHostPort("127.0.0.1",strconv.Itoa(port)),s.childDone,nil)
}

func launchMihomo(ctx context.Context, s *Session, binary, dir string, cfg []byte) error {
    work,err := os.MkdirTemp(dir,"mh-")
	if err != nil{return err}
	s.cleanup=func(){_ = os.RemoveAll(work)}
	cmd := exec.CommandContext(ctx,binary,"-d",work,"-f","-")
	cmd.Dir=work
	cmd.Stdin=bytes.NewReader(cfg)
	for _, v := range os.Environ() {
        k := strings.ToUpper(strings.SplitN(v, "=", 2)[0])
        if !strings.HasPrefix(k, "CLASH_") && !strings.HasPrefix(k, "MIHOMO_") {
            cmd.Env = append(cmd.Env, v)
        }
    }
	cmd.Env=append(cmd.Env,"GOMAXPROCS=2","GOMEMLIMIT=48MiB")
	prepareProcess(cmd)
	cmd.WaitDelay=2*time.Second
	var once sync.Once
	s.childStop=func(){once.Do(func(){stopProcess(cmd)})}
	cmd.Cancel=func()error{s.childStop();return nil}
	release,err := startNativeProcess(cmd)
	if err != nil{return err}
	s.child=cmd;s.childDone=make(chan struct{})
	go func() {
		_ = cmd.Wait()
		release()
		close(s.childDone)
	}()
	return nil
}
