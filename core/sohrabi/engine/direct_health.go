package engine

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
)

// The web-only SSH exit can be fast even when sshd stalls on AAAA targets.
// Race the existing HTTPS checks with a numeric, TLS-verified endpoint.
// No probe may use a direct connection or cause a second SSH login.
func privateHealth(parent context.Context, addr string) (time.Duration, error) {
	ctx, cancel := context.WithTimeout(parent, 13*time.Second)
	defer cancel()
	start := time.Now()
	ok := make(chan bool, 2)
	go func() {
		_, err := probeHTTPSWithin(ctx, addr, "", "", 13*time.Second)
		ok <- err == nil
	}()
	go func() {
		client, tr := socksClient(addr, "", "", 10*time.Second)
		defer tr.CloseIdleConnections()
		req, _ := http.NewRequestWithContext(ctx, "GET", "https://1.1.1.1/cdn-cgi/trace", nil)
		res, err := client.Do(req)
		if err != nil {
			ok <- false
			return
		}
		defer res.Body.Close()
		data, err := io.ReadAll(io.LimitReader(res.Body, 4096))
		if err == nil && res.StatusCode == 200 {
			for _, line := range strings.Split(string(data), "\n") {
				if strings.HasPrefix(line, "ip=") && net.ParseIP(strings.TrimSpace(line[3:])) != nil {
					ok <- true
					return
				}
			}
		}
		ok <- false
	}()
	for range 2 {
		select {
		case yes := <-ok:
			if yes {
				return time.Since(start), nil
			}
		case <-ctx.Done():
			return 0, errors.New("SSH_HTTPS")
		}
	}
	return 0, errors.New("SSH_HTTPS")
}
