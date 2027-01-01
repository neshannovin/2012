// SPDX-License-Identifier: GPL-3.0-or-later
package engine

import (
	"context"
	"encoding/json"
	"errors"
	"sohrabi-core/sohrabi/profile"
	"sohrabi-core/sohrabi/sharelink"
	"strings"
	"time"
)

// This control message is never loaded from a subscription or profile.
type routePlan struct {
	Session  int64             `json:"session"`
	From     string            `json:"from"`
	Auto     bool              `json:"auto"`
	Approve  string            `json:"approve"`
	Reject   string            `json:"reject"`
	Choices  []profile.Profile `json:"choices"`
	expires  time.Time
	lastMove time.Time
	wake     chan struct{}
}

func securePath(p profile.Profile) bool {
	n, err := sharelink.Parse(p.ShareLink)
	if err != nil || n.AllowInsecure || chainOf(p) != "" {
		return false
	}
	for key, value := range n.Query {
		switch strings.ToLower(key) {
		case "allowinsecure", "allow_insecure", "insecure", "skip-cert-verify", "skip_cert_verify":
			if value != "0" && !strings.EqualFold(value, "false") && value != "" {
				return false
			}
		}
	}
	switch n.Kind {
	case "vless", "vmess", "trojan":
		return n.Security == "tls" || (n.Security == "reality" && n.PublicKey != "")
	case "tuic", "anytls", "hysteria2", "hysteria":
		return n.Security == "tls"
	case "wireguard":
		return true
	}
	return false
}

// Restrict a decision to one live session and exactly one current path.
func (m *Manager) UpdateRoutes(raw string) error {
	var plan routePlan
	if len(raw) > 512<<10 || json.Unmarshal([]byte(raw), &plan) != nil || len(plan.Choices) > 10 {
		return errors.New("invalid path update")
	}
	usable := make([]profile.Profile, 0, len(plan.Choices))
	for _, q := range plan.Choices {
		if q.ID == "" || q.ID == plan.From || q.Validate() != nil || !securePath(q) {
			continue
		}
		q.Advanced = nil
		usable = append(usable, q)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if (m.routes.From != "" && m.routes.From != plan.From) || m.cancel == nil || m.startedAt.UnixMilli() != plan.Session || m.prof.ID != plan.From ||
		(m.state != StateConnected && m.state != StateReconnecting) {
		return errors.New("connection has changed")
	}
	if m.suggest != nil && time.Now().After(m.offerUntil) {
		m.suggest = nil
		m.routes.Approve = ""
	}
	if m.suggest != nil && m.suggest.ID == plan.Reject {
		m.suggest = nil
	}
	if plan.Approve != "" && (m.suggest == nil || m.suggest.ID != plan.Approve) {
		return errors.New("path offer expired")
	}
	if plan.Approve == "" && m.routes.From == plan.From && m.suggest != nil && plan.Reject == "" {
		plan.Approve = m.routes.Approve
	}
	if m.suggest != nil {
		found := false
		for _, q := range usable {
			if q.ID != m.suggest.ID {
				continue
			}
			for _, old := range m.routes.Choices {
				if old.ID == q.ID && old.ShareLink == q.ShareLink {
					found = true
					break
				}
			}
		}
		if !found && plan.Approve != "" {
			m.suggest = nil
			m.routes.Approve = ""
			return errors.New("path changed")
		}
		if !found {
			m.suggest = nil
			plan.Approve = ""
		}
	}
	plan.Choices = usable
	plan.expires = time.Now().Add(10 * time.Minute)
	plan.wake = m.routes.wake
	plan.lastMove = m.routes.lastMove
	m.routes = plan
	if plan.Approve != "" || (plan.Auto && m.suggest != nil) {
		select {
		case plan.wake <- struct{}{}:
		default:
		}
	}
	return nil
}

type preparedPath struct {
	ctx    context.Context
	result candidateResult
	cancel context.CancelFunc
}

// Check twice before moving the board. The slower of the two responses wins
// the comparison, so one lucky handshake cannot trigger a move.
func (m *Manager) replacement(ctx context.Context, current profile.Profile, ms int64, reason string, cursor *int) *preparedPath {
	m.mu.Lock()
	plan := m.routes
	if m.suggest != nil && time.Now().After(m.offerUntil) {
		m.suggest = nil
		m.routes.Approve = ""
		plan.Approve = ""
	}
	waiting := m.suggest != nil && plan.Approve == "" && !plan.Auto
	m.mu.Unlock()
	if waiting || time.Now().After(plan.expires) || plan.From != baseID(current.ID) ||
		len(plan.Choices) == 0 || current.Kind == "aether" || current.Kind == "warp" || chainOf(current) != "" {
		return nil
	}
	if plan.Approve == "" && reason != "dead" && time.Since(plan.lastMove) < 90*time.Second {
		return nil
	}
	if reason == "dead" && time.Since(plan.lastMove) < 15*time.Second && plan.Approve == "" {
		return nil
	}
	for i := 0; i < len(plan.Choices); i++ {
		q := plan.Choices[*cursor%len(plan.Choices)]
		*cursor = *cursor + 1
		if plan.Approve != "" && plan.Approve != q.ID {
			continue
		}
		if q.ShareLink == current.ShareLink || q.ID == baseID(current.ID) {
			continue
		}
		q.Routing, q.CustomRules, q.Network = current.Routing, current.CustomRules, current.Network
		q.Fragment, q.BlockIPv6, q.BlockSTUN, q.KillSwitch = current.Fragment, current.BlockIPv6, current.BlockSTUN, current.KillSwitch
		pathCtx, cancel := context.WithCancel(ctx)
		failed := func() {
			cancel()
			m.mu.Lock()
			if m.routes.Approve == q.ID {
				m.routes.Approve = ""
				m.suggest = nil
			}
			m.mu.Unlock()
		}
		result := m.evaluate(pathCtx, q)
		if result.err != nil || result.session == nil {
			failed()
			return nil
		}
		second, err := probeHTTPSWithin(pathCtx, result.session.SocksAddr(), "", "", 5*time.Second)
		m.recordPath(q, second, err)
		result.delay = max(result.delay, second)
		delay := max(int64(1), result.delay.Milliseconds())
		if err != nil || ctx.Err() != nil || (plan.Approve == "" && reason != "dead" && (delay*100 > ms*75 || ms-delay < 90)) {
			closeCandidate(result)
			failed()
			return nil
		}
		m.mu.Lock()
		live := m.routes
		valid := false
		for _, candidate := range live.Choices {
			if candidate.ID == q.ID && candidate.ShareLink == q.ShareLink {
				valid = true
				break
			}
		}
		if valid && live.From == plan.From && live.Session == plan.Session && !time.Now().After(live.expires) && ctx.Err() == nil && m.cancel != nil {
			if (live.Auto && plan.Auto) || (live.Approve == q.ID && time.Now().Before(m.offerUntil)) {
				m.routes.lastMove = time.Now()
				m.routes.Approve = ""
				m.routes.Choices = nil
				m.suggest = nil
				m.routes.From = q.ID
				m.mu.Unlock()
				return &preparedPath{pathCtx, result, cancel}
			}
			if plan.Approve != "" || plan.Auto {
				m.mu.Unlock()
				closeCandidate(result)
				cancel()
				return nil
			}
			m.suggest = &Suggestion{ID: q.ID, Name: q.Name, DelayMs: delay, CurrentMs: ms, Reason: reason}
			m.offerUntil = time.Now().Add(75 * time.Second)
		}
		m.mu.Unlock()
		closeCandidate(result)
		cancel()
		return nil
	}
	return nil
}

// A falling transfer rate triggers a latency check only. Idle time and a
// completed download must never be interpreted as evidence of path failure.
type rateWindow struct {
	up, down         uint64
	highUp, highDown float64
	falls            int
}

func (w *rateWindow) sample(s *sharelink.Session) bool {
	u, d := s.Traffic()
	du, dd := float64(deltaBytes(u, w.up)), float64(deltaBytes(d, w.down))
	w.up, w.down = u, d
	drop := func(v, peak float64) bool { return v > 4096 && peak > 256*1024 && v < peak*.30 }
	if drop(du, w.highUp) || drop(dd, w.highDown) {
		w.falls++
	} else {
		w.falls = 0
	}
	w.highUp = max(du, w.highUp*.86)
	w.highDown = max(dd, w.highDown*.86)
	return w.falls >= 2
}

func (m *Manager) watch(ctx context.Context, winner candidateResult, active profile.Profile, saver bool, cursor *int) *preparedPath {
	m.mu.Lock()
	wake := m.routes.wake
	m.mu.Unlock()
	base := max(float64(70), float64(winner.delay.Milliseconds()))
	every := 12 * time.Second
	if saver {
		every = 30 * time.Second
	}
	timer := time.NewTimer(every)
	ticker := time.NewTicker(4 * time.Second)
	defer timer.Stop()
	defer ticker.Stop()
	w := rateWindow{}
	w.up, w.down = winner.session.Traffic()
	missed, slow, stable := 0, 0, 0
	lastProbe := time.Now()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-winner.session.Done():
			return nil
		case <-m.nudge:
			return nil
		case <-wake:
			m.mu.Lock()
			offer := m.suggest
			m.mu.Unlock()
			if offer != nil {
				if next := m.replacement(ctx, active, offer.CurrentMs, offer.Reason, cursor); next != nil {
					return next
				}
			}
			continue
		case <-ticker.C:
			if !w.sample(winner.session) || time.Since(lastProbe) < 7*time.Second {
				continue
			}
		case <-timer.C:
		}
		lastProbe = time.Now()
		var d time.Duration
		var err error
		if active.Kind == "sohrabissh" {
			d, err = privateHealth(ctx, winner.session.SocksAddr())
		} else {
			d, err = probeHTTPSWithin(ctx, winner.session.SocksAddr(), "", "", 6*time.Second)
		}
		if ctx.Err() != nil {
			return nil
		}
		m.recordPath(active, d, err)
		ms := max(int64(1), d.Milliseconds())
		m.mu.Lock()
		m.proxyHealthy = err == nil
		if err == nil {
			m.proxyRTT = float64(ms)
		}
		m.mu.Unlock()
		if err != nil {
			missed++
			stable = 0
			if missed >= 2 {
				return m.replacement(ctx, active, 0, "dead", cursor)
			}
			timer.Reset(2 * time.Second)
			continue
		}
		missed = 0
		if float64(ms) > max(350.0, base*1.65) || ms > 1150 || (w.falls >= 2 && float64(ms) > base*1.3) {
			slow++
			stable = 0
			if slow >= 2 {
				if next := m.replacement(ctx, active, ms, "slow", cursor); next != nil {
					return next
				}
			}
			if slow == 1 {
				timer.Reset(3 * time.Second)
			} else {
				timer.Reset(every)
			}
		} else {
			slow = 0
			stable++
			if stable == 2 {
				m.mu.Lock()
				if m.suggest != nil && m.suggest.Reason == "slow" && m.routes.Approve == "" {
					m.suggest = nil
				}
				m.mu.Unlock()
			}
			base = .8*base + .2*float64(ms)
			if stable >= 4 {
				timer.Reset(2 * every)
			} else {
				timer.Reset(every)
			}
		}
	}
}
