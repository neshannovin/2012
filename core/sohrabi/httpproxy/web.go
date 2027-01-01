// Optional Windows private SSH web mode. Only the active SOCKS path may
// resolve these destinations. The browser still performs the TLS handshake.
package httpproxy

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

type webEntry struct {
	address string
	expires time.Time
}

type webResolver struct {
	mu    sync.Mutex
	cache map[string]webEntry
	slots chan struct{}
}

func webHost(target string) string {
	h, port, err := net.SplitHostPort(target)
	if err != nil || port != "443" || len(h) > 253 {
		return ""
	}
	h = strings.ToLower(strings.TrimSuffix(h, "."))
	for _, d := range []string{"google.com", "youtube.com", "googlevideo.com", "ytimg.com", "youtubei.googleapis.com", "youtube-nocookie.com", "gstatic.com", "ggpht.com"} {
		if h == d || strings.HasSuffix(h, "."+d) {
			return h
		}
	}
	return ""
}

func (s *Server) webAddress(target string) string {
	w := s.web
	if w == nil {
		return target
	}
	h := webHost(target)
	if h == "" {
		return target
	}
	w.mu.Lock()
	item := w.cache[h]
	w.mu.Unlock()
	if time.Now().Before(item.expires) {
		return item.address
	}
	select {
	case w.slots <- struct{}{}:
		defer func() { <-w.slots }()
	default:
		return target
	}
	ctx, cancel := context.WithTimeout(s.ctx, 1800*time.Millisecond)
	defer cancel()
	tr := &http.Transport{
		DisableKeepAlives: true,
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			return DialSOCKS5(ctx, s.socksAddr, "1.1.1.1:443", s.user, s.pass)
		},
	}
	defer tr.CloseIdleConnections()
	req, err := http.NewRequestWithContext(ctx, "GET", "https://1.1.1.1/dns-query?type=A&name="+url.QueryEscape(h), nil)
	if err != nil {
		return target
	}
	req.Header.Set("Accept", "application/dns-json")
	res, err := tr.RoundTrip(req)
	if err != nil {
		return target
	}
	defer res.Body.Close()
	var data struct {
		Answer []struct {
			Type int
			Data string
			TTL  int
		}
	}
	if res.StatusCode != 200 || json.NewDecoder(io.LimitReader(res.Body, 65536)).Decode(&data) != nil {
		return target
	}
	for _, a := range data.Answer {
		ip := net.ParseIP(a.Data).To4()
		if a.Type != 1 || !ip.IsGlobalUnicast() || ip.IsPrivate() || ip[0] == 0 || ip[0] >= 224 || (ip[0] == 100 && ip[1]&192 == 64) {
			continue
		}
		addr := net.JoinHostPort(ip.String(), "443")
		if a.TTL > 0 {
			w.mu.Lock()
			if len(w.cache) >= 256 {
				clear(w.cache)
			}
			w.cache[h] = webEntry{addr, time.Now().Add(time.Duration(min(60, a.TTL)) * time.Second)}
			w.mu.Unlock()
		}
		return addr
	}
	return target
}
