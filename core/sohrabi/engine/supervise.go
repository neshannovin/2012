package engine

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"sohrabi-core/sohrabi/profile"
	"sohrabi-core/sohrabi/sharelink"
	"sohrabi-core/sohrabi/switchboard"
)

func batterySaver(p profile.Profile) bool {
	return p.Network == "metered" || (p.Advanced != nil && p.Advanced["batterySaver"] == true)
}

// evaluate opens a private session and takes its first sample. A healthy
// session is returned open so it can become the active path instantly.
func (m *Manager) evaluate(ctx context.Context, p profile.Profile) candidateResult {
	session, err := m.startSession(ctx, p, nil)
	if err != nil {
		m.recordPath(p, 0, err)
		return candidateResult{p: p, err: err}
	}
	d1, err := probeHTTPSWithin(ctx, session.SocksAddr(), "", "", 5*time.Second)
	m.recordPath(p, d1, err)
	if err != nil {
		_ = session.Close()
		return candidateResult{p: p, err: err}
	}
	return candidateResult{p: p, session: session, delay: d1}
}

func (m *Manager) markActive(c candidateResult) {
	m.mu.Lock()
	m.prof.ID, m.prof.Name = baseID(c.p.ID), c.p.Name
	m.proxyRTT = float64(c.delay) / float64(time.Millisecond)
	m.proxyHealthy = true
	if m.suggest != nil && m.suggest.Reason == "dead" {
		m.suggest = nil
		m.routes.Approve = ""
	}
	m.path = ""
	if i := strings.Index(c.p.ID, variantSep); i >= 0 {
		m.path = "clean-ip " + strings.ReplaceAll(c.p.ID[i+len(variantSep):], "-", ".")
	}
	m.exit = ExitInfo{}
	m.mu.Unlock()
}

func (m *Manager) refreshExit(ctx context.Context, socks string) {
	go func() {
		ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
		defer cancel()
		info, err := exitTrace(ctx, socks, "", "", 7*time.Second)
		if err != nil {
			return
		}
		m.mu.Lock()
		if ctx.Err() == nil && m.meter != nil && m.meter.SocksAddr() == socks {
			m.exit = info
		}
		m.mu.Unlock()
	}()
}

// leanRace keeps a race to a single path when the best candidate has already
// proven itself in this session. Every extra Xray instance costs RAM and CPU,
// so a second one is only started when there is no trustworthy leader.
func (m *Manager) leanRace(race []profile.Profile) []profile.Profile {
	if len(race) < 2 {
		return race
	}
	top := race[0]
	if m.quality.samples(top.ID) > 0 && m.quality.score(top.ID) < 900 {
		return race[:1]
	}
	return race
}

func (m *Manager) superviseProxy(ctx context.Context, done chan struct{}, p profile.Profile, vpn bool) {
	defer close(done)
	board, err := switchboard.Listen(net.JoinHostPort("127.0.0.1", strconv.Itoa(p.SocksPort)))
	if err != nil {
		m.setError(errors.New("local SOCKS port is unavailable"))
		m.clearCancel()
		return
	}
	defer board.Close()
	var attach func() error
	if vpn {
		defer func() {
			m.mu.Lock()
			if m.done != done || m.state != StateError {
				m.mu.Unlock()
				return
			}
			srv, cancel := m.httpSrv, m.cancel
			m.httpSrv, m.cancel, m.meter = nil, nil, nil
			m.mu.Unlock()
			if cancel != nil {
				cancel()
			}
			if srv != nil {
				srv.Close()
			}
		}()
		// Keep the interface while rebuilding the same upstream. The board refuses
		// requests until a verified route exists and never forwards directly.
		parent := ctx
		controlled, abort := context.WithCancel(parent)
		defer abort()
		ctx = controlled
		var tunnel *sharelink.Session
		defer func() {
			if tunnel != nil {
				_ = tunnel.Close()
				m.mu.Lock()
				m.tunAttached = false
				m.mu.Unlock()
				if parent.Err() == nil && controlled.Err() != nil {
					m.setError(errors.New("Windows tunnel stopped unexpectedly"))
				}
			}
		}()
		attach = func() error {
			if tunnel != nil {
				return nil
			}
			t, e := sharelink.OpenDesktopTunnel(controlled, m.opts.DataDir, p.SocksPort, p.Kind == "sohrabissh" && p.ID == "radar-private-web")
			if e != nil {
				return e
			}
			tunnel = t
			m.mu.Lock()
			m.tunAttached = true
			m.mu.Unlock()
			go func() {
				select {
				case <-controlled.Done():
				case <-t.Done():
					abort()
				}
			}()
			return nil
		}
	}
	failures := 0
	saver := batterySaver(p)
	m.mu.Lock()
	routeWake := m.routes.wake
	m.mu.Unlock()
	locked := false
	active := p
	cursor := 0
	var staged *preparedPath
	defer func() {
		if staged != nil {
			staged.cancel()
			closeCandidate(staged.result)
		}
	}()
	for ctx.Err() == nil {
		var winner candidateResult
		var attemptCtx context.Context
		var cancel context.CancelFunc
		var err error
		var race []profile.Profile
		if staged != nil {
			attemptCtx, cancel, winner = staged.ctx, staged.cancel, staged.result
			staged = nil
			active = winner.p
			m.mu.Lock()
			m.switches++
			m.suggest = nil
			m.mu.Unlock()
		} else {
			attemptCtx, cancel = context.WithCancel(ctx)
			if locked {
				race = []profile.Profile{active}
			} else {
				race, _ = m.candidates(attemptCtx, p)
				if p.Advanced["pairRace"] != true {
					race = m.leanRace(race)
				}
			}
			var standby candidateResult
			winner, standby, err = m.race(attemptCtx, race)
			closeCandidate(standby)
		}
		if err != nil {
			cancel()
			if ctx.Err() != nil {
				return
			}
			if p.Kind == "sohrabissh" && (!locked && failures >= 1 || strings.Contains(err.Error(), "SSH_PIN") || strings.Contains(err.Error(), "SSH_KEY") || strings.Contains(err.Error(), "SSH_AUTH:") || strings.HasSuffix(err.Error(), "SSH_AUTH")) {
				m.setError(err)
				m.mu.Lock()
				srv, stop := m.httpSrv, m.cancel
				m.httpSrv, m.cancel = nil, nil
				m.mu.Unlock()
				if stop != nil {
					stop()
				}
				if srv != nil {
					srv.Close()
				}
				return
			}
			if errors.Is(err, sharelink.ErrUnsupported) && len(race) == 1 {
				m.setError(err)
				m.clearCancel()
				return
			}
			failures++
			m.mu.Lock()
			m.state = StateReconnecting
			m.lastErr = err.Error()
			m.restarts++
			m.mu.Unlock()
			if locked {
				staged = m.replacement(ctx, active, 0, "dead", &cursor)
				if staged != nil {
					continue
				}
			}
			// Before the first success every retry tries NEW candidates (failed ones
			// are penalised), so retry quickly instead of backing off for seconds.
			wait := backoffDelay(failures)
			if !locked && failures <= 6 {
				wait = 400 * time.Millisecond
			}
			select {
			case <-ctx.Done():
				return
			case <-m.nudge:
			case <-routeWake:
				if locked {
					staged = m.replacement(ctx, active, 0, "dead", &cursor)
				}
			case <-time.After(wait):
			}
			continue
		}
		failures = 0
		if !locked {
			locked = true
			active = winner.p
			active.Advanced = nil
			if c := chainOf(p); c != "" {
				active.Advanced = map[string]any{"chainVia": c}
			}
		}
		m.mu.Lock()
		m.meter = winner.session
		m.baseUp, m.baseDown = winner.session.Traffic()
		m.rateMu.Lock()
		m.lastAt = time.Now()
		m.lastUp, m.lastDown = m.carriedUp, m.carriedDown
		m.upRate, m.downRate = 0, 0
		m.rateMu.Unlock()
		m.mu.Unlock()
		board.SetTarget(winner.session.SocksAddr())
		if attach != nil {
			if err := attach(); err != nil {
				board.SetTarget("")
				cancel()
				closeCandidate(winner)
				if ctx.Err() == nil {
					m.setError(err)
				}
				return
			}
		}
		m.markActive(winner)
		m.mu.Lock()
		m.state = StateConnected
		m.lastErr, m.progress = "", ""
		if m.connectedAt.IsZero() {
			m.connectedAt = time.Now()
		}
		m.mu.Unlock()
		m.refreshExit(attemptCtx, winner.session.SocksAddr())
		m.logf("INFO", "verified proxy ready")
		staged = m.watch(ctx, winner, active, saver, &cursor)
		if staged != nil {
			board.SetTarget(staged.result.session.SocksAddr())
		} else {
			board.SetTarget("")
		}
		m.mu.Lock()
		m.carriedUp, m.carriedDown = m.totalsLocked(true)
		m.meter = nil
		m.mu.Unlock()
		cancel()
		closeCandidate(winner)
		if ctx.Err() != nil {
			return
		}
		if staged != nil {
			continue
		}
		m.mu.Lock()
		m.state = StateReconnecting
		m.restarts++
		m.mu.Unlock()
	}
}

// LeakCheck compares the tunnel exit with the device's direct IP and reports
// the active guards. It is a proxy-path observation, not an OS firewall audit.
func (m *Manager) LeakCheck(ctx context.Context) (map[string]any, error) {
	st := m.Status()
	if st.State != StateConnected || st.SocksAddr == "" {
		return nil, errors.New("connect before checking")
	}
	m.mu.Lock()
	p := m.prof
	m.mu.Unlock()
	if proxyProfile(p) {
		p.SocksUser, p.SocksPass = "", ""
	}
	exit, err := exitTrace(ctx, st.SocksAddr, p.SocksUser, p.SocksPass, 10*time.Second)
	if err != nil {
		return nil, errors.New("exit IP check through tunnel failed")
	}
	direct := ""
	dctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	if req, e := http.NewRequestWithContext(dctx, http.MethodGet, "https://api.ipify.org?format=json", nil); e == nil {
		client := &http.Client{Transport: &http.Transport{Proxy: nil, DisableKeepAlives: true}, Timeout: 6 * time.Second}
		if res, e := client.Do(req); e == nil {
			var body struct {
				IP string `json:"ip"`
			}
			if res.StatusCode == 200 && json.NewDecoder(io.LimitReader(res.Body, 4096)).Decode(&body) == nil && net.ParseIP(body.IP) != nil {
				direct = body.IP
			}
			res.Body.Close()
		}
	}
	tunneled := direct == "" || direct != exit.IP
	score := 40
	if tunneled {
		score += 30
	}
	if p.BlockIPv6 {
		score += 15
	}
	if p.BlockSTUN {
		score += 15
	}
	return map[string]any{
		"exitIp": exit.IP, "country": exit.Country, "colo": exit.Colo, "warp": exit.Warp,
		"directIpKnown": direct != "", "sameAsDirect": direct != "" && direct == exit.IP,
		"tunneled": tunneled, "osWide": st.TunAttached || m.opts.Platform == "android",
		"dns":       "DoH (1.1.1.1) resolved inside the tunnel; system resolver is not used for proxied names",
		"ipv6Guard": p.BlockIPv6, "stunGuard": p.BlockSTUN, "score": score,
		"platform": m.opts.Platform,
		"warning":  "A proxy-path observation only. Android full-device blocking needs system Always-on VPN + Block connections without VPN. On Windows, apps that ignore the system proxy are outside this check.",
	}, nil
}
