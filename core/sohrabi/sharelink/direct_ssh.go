// SPDX-License-Identifier: GPL-3.0-or-later
package sharelink

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/ssh"
)

// Authenticate exactly once per live exit. Never pass the key to a helper,
// a command line, a known_hosts cache, or a generated configuration file.
func openPrivateSSH(ctx context.Context, n Node) (*ssh.Client, error) {
	key, err := ssh.ParsePrivateKey([]byte(n.Password))
	if err != nil || key.PublicKey().Type() != ssh.KeyAlgoED25519 {
		return nil, errors.New("SSH_KEY")
	}
	host, _, _, rest, err := ssh.ParseAuthorizedKey([]byte(n.PublicKey))
	if err != nil || len(rest) != 0 || host.Type() != ssh.KeyAlgoED25519 {
		return nil, errors.New("SSH_PIN")
	}
	addr := net.JoinHostPort(n.Host, strconv.Itoa(n.Port))
	conn, err := (&net.Dialer{Timeout: 8 * time.Second, KeepAlive: 25 * time.Second}).DialContext(ctx, "tcp", addr)
	if err != nil {
		return nil, errors.New("SSH_TCP")
	}
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	_ = conn.SetDeadline(time.Now().Add(15 * time.Second))
	verified, mismatch := false, false
	verify := ssh.FixedHostKey(host)
	cfg := &ssh.ClientConfig{
		User: "sohrabiexit", Auth: []ssh.AuthMethod{ssh.PublicKeys(key)},
		HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(name string, remote net.Addr, k ssh.PublicKey) error {
			e := verify(name, remote, k)
			verified = e == nil
			mismatch = e != nil
			return e
		},
	}
	c, ch, req, err := ssh.NewClientConn(conn, addr, cfg)
	if err != nil {
		_ = conn.Close()
		switch {
		case mismatch:
			return nil, errors.New("SSH_PIN")
		case verified && strings.Contains(err.Error(), "unable to authenticate"):
			return nil, errors.New("SSH_AUTH")
		case verified:
			return nil, errors.New("SSH_AUTH_INTERRUPTED")
		default:
			return nil, errors.New("SSH_HANDSHAKE")
		}
	}
	_ = conn.SetDeadline(time.Time{})
	return ssh.NewClient(c, ch, req), nil
}

// Xray retains the application's DNS, TUN, route policy and traffic counters.
// Its private loopback upstream forwards only web TCP, always via this SSH client.
func startPrivateSSH(ctx context.Context, s *Session, n Node) (int, error) {
	client, err := openPrivateSSH(ctx, n)
	if err != nil {
		return 0, err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		client.Close()
		return 0, errors.New("SSH_LISTEN")
	}
	done := make(chan struct{})
	s.childDone = done
	var once sync.Once
	s.cleanup = func() { once.Do(func() { ln.Close(); client.Close() }) }
	go func() { _ = client.Wait(); ln.Close(); close(done) }()
	go func() {
		slots := make(chan struct{}, 128)
		for {
			local, e := ln.Accept()
			if e != nil {
				return
			}
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); forwardPrivate(ctx, local, client) }()
			default:
				local.Close()
			}
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func forwardPrivate(ctx context.Context, local net.Conn, client *ssh.Client) {
	defer local.Close()
	stop := context.AfterFunc(ctx, func() { local.Close() })
	defer stop()
	local.SetDeadline(time.Now().Add(18 * time.Second))
	var buf [256]byte
	read := func(count int) bool { _, err := io.ReadFull(local, buf[:count]); return err == nil }
	if !read(2) || buf[0] != 5 {
		return
	}
	count := int(buf[1])
	if !read(count) {
		return
	}
	noAuth := false
	for _, method := range buf[:count] {
		if method == 0 {
			noAuth = true
		}
	}
	if !noAuth {
		local.Write([]byte{5, 255})
		return
	}
	if _, err := local.Write([]byte{5, 0}); err != nil {
		return
	}
	reply := func(code byte) error { _, err := local.Write([]byte{5, code, 0, 1, 0, 0, 0, 0, 0, 0}); return err }
	if !read(4) || buf[0] != 5 || buf[1] != 1 || buf[2] != 0 {
		reply(7)
		return
	}
	var host string
	switch buf[3] {
	case 1:
		if !read(4) {
			return
		}
		host = net.IP(buf[:4]).String()
	case 3:
		if !read(1) {
			return
		}
		size := int(buf[0])
		if size == 0 || !read(size) {
			return
		}
		host = string(buf[:size])
		if strings.ContainsAny(host, "\x00\r\n:/[]") {
			reply(8)
			return
		}
	default:
		reply(8)
		return
	}
	if !read(2) {
		return
	}
	port := int(binary.BigEndian.Uint16(buf[:2]))
	if port != 80 && port != 443 {
		reply(2)
		return
	}
	dctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	peer, err := client.DialContext(dctx, "tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	cancel()
	if err != nil {
		reply(5)
		return
	}
	defer peer.Close()
	if reply(0) != nil {
		return
	}
	local.SetDeadline(time.Time{})
	go func() {
		_, err := io.Copy(peer, local)
		if cw, ok := peer.(interface{ CloseWrite() error }); ok && err == nil {
			cw.CloseWrite()
		} else {
			peer.Close()
		}
	}()
	_, _ = io.Copy(local, peer)
}
