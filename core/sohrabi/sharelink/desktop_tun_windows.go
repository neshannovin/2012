// SPDX-License-Identifier: GPL-3.0-or-later
package sharelink

import (
    "context"
    "encoding/json"
    "errors"
    "net"
    "os"
    "path/filepath"
    "strings"
    "time"

    "golang.org/x/sys/windows"
)

func CheckDesktopTunnel() error {
    if !windows.GetCurrentProcessToken().IsElevated() {
        return errors.New("Windows full tunnel requires Run as administrator")
    }
    return nil
}

// Use the bundled Mihomo TUN stack. Keep its process and routing lifetime
// tied to this connection, separate from per-candidate proxy processes.
func OpenDesktopTunnel(parent context.Context, dir string, port int, webCompat bool) (*Session, error) {
    if err := CheckDesktopTunnel(); err != nil { return nil, err }
    exe, err := os.Executable()
    if err != nil { return nil, err }
    root := filepath.Dir(exe)
    binary := filepath.Join(root, "mihomo.exe")
    if _, err = os.Stat(binary); err != nil { return nil, errors.New("Mihomo is missing from the installation") }
    const device = "SohrabiTun"
    if adapter, _ := net.InterfaceByName(device); adapter != nil && adapter.Flags&net.FlagUp != 0 {
        return nil, errors.New("SohrabiTun is already active")
    }
    // Only route sockets opened by our installed upstream engines outside
    // the virtual adapter. Matching a basename alone would exempt unrelated apps.
    rules := []string{}
    for _, name := range []string{"sohrabi-core.exe","mihomo.exe","aether.exe","psiphon-tunnel-core.exe","pt/psiphon-tunnel-core.exe","pt/aether.exe"} {
        path := filepath.Join(root, name)
        if strings.Contains(path,",") { return nil, errors.New("TUN needs an installation path without commas") }
        if _, e := os.Stat(path); e == nil { rules = append(rules, "PROCESS-PATH,"+path+",DIRECT") }
    }
    mtu := 1400
    servers := []string{"https://1.1.1.1/dns-query#SohrabiProxy"}
    if webCompat {
        // The private SSH web exit carries TCP only. Reject HTTP/3 early so
        // browsers can retry HTTPS over TCP. Keep engine exemptions first.
        rules = append(rules, "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT")
        mtu = 1280
        servers = append(servers, "https://9.9.9.9/dns-query#SohrabiProxy")
    }
    rules = append(rules, "IP-CIDR6,::/0,REJECT,no-resolve", "MATCH,SohrabiProxy")
    cfg, err := json.Marshal(map[string]any{
        "mode":"rule", "allow-lan":false, "log-level":"silent", "ipv6":true,
        "find-process-mode":"strict", "profile":map[string]bool{"store-selected":false},
        "tun":map[string]any{
            "enable":true, "device":device, "stack":"gvisor", "mtu":mtu,
            "auto-route":true, "auto-detect-interface":true, "strict-route":true,
            "inet6-address":[]string{"fdfe:dcba:9876::1/126"},
            "dns-hijack":[]string{"any:53","tcp://any:53"},
        },
        "dns":map[string]any{
            "enable":true, "ipv6":false, "enhanced-mode":"redir-host",
            "nameserver":servers,
        },
        "proxies":[]any{map[string]any{"type":"socks5","server":"127.0.0.1","port":port,"udp":true,"name":"SohrabiProxy"}},
        "rules":rules,
    })
    if err != nil { return nil,err }
    ctx,cancel := context.WithCancel(parent)
    s := &Session{cancel:cancel,done:make(chan struct{})}
    if err = launchMihomo(ctx,s,binary,dir,cfg); err != nil { _ = s.Close(); return nil,err }
    timer := time.NewTimer(15*time.Second)
    defer timer.Stop()
    poll := time.NewTicker(150*time.Millisecond)
    defer poll.Stop()
    for {
        select {
        case <-ctx.Done():
            _ = s.Close()
            return nil, ctx.Err()
        case <-timer.C:
            _ = s.Close()
            return nil,errors.New("Windows TUN adapter did not become ready")
        case <-s.childDone:
            _ = s.Close()
            return nil,errors.New("Windows TUN initialization failed. Check administrator access and other VPNs")
        case <-poll.C:
            iface,e := net.InterfaceByName(device)
            if e != nil || iface.Flags&net.FlagUp == 0 { continue }
            addrs,_ := iface.Addrs()
            for _,a := range addrs {
                ip,_,e := net.ParseCIDR(a.String())
                if e == nil && ip.To4()!=nil && !ip.IsLinkLocalUnicast() {
                    go func(){
                        select { case <-ctx.Done(): case <-s.childDone: }
                        _ = s.Close()
                    }()
                    return s,nil
                }
            }
        }
    }
}
