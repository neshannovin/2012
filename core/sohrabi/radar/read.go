// Package radar reads a fixed, restricted SSH command on the user's own server.
package radar

import (
	"bufio"
	"bytes"
	"crypto/ed25519"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

var address = regexp.MustCompile("^[a-zA-Z0-9.-]{1,253}$")
var denied = errors.New("radar unavailable")

type request struct {
	Code  string   `json:"code"`
	Proxy string   `json:"proxy"`
	IDs   []string `json:"ids"`
	Tag   string   `json:"tag"`
}

// Read never sends the private key or an arbitrary SSH command to the server.
func Read(raw string) (string, error) {
	var r request
	if len(raw) > 4096 || json.Unmarshal([]byte(raw), &r) != nil || len(r.IDs) > 12 {
		return "", denied
	}
	p := strings.Split(r.Code, "|")
	if len(p) != 6 || p[0] != "SR2" || !address.MatchString(p[1]) {
		return "", denied
	}
	port, err := strconv.Atoi(p[2])
	if err != nil || port < 1 || port > 65535 {
		return "", denied
	}
	seed, err := hex.DecodeString(p[4])
	if err != nil || len(seed) != ed25519.SeedSize {
		return "", denied
	}
	signer, err := ssh.NewSignerFromKey(ed25519.NewKeyFromSeed(seed))
	if err != nil {
		return "", denied
	}
	cfg := &ssh.ClientConfig{
		User: "sohrabiview",
		Auth: []ssh.AuthMethod{ssh.PublicKeys(signer)},
		HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(_ string, _ net.Addr, k ssh.PublicKey) error {
			if ssh.FingerprintSHA256(k) != p[3] {
				return denied
			}
			return nil
		},
	}
	target := net.JoinHostPort(p[1], strconv.Itoa(port))
	dial := target
	if r.Proxy != "" {
		h, _, e := net.SplitHostPort(r.Proxy)
		if e != nil || !net.ParseIP(h).IsLoopback() {
			return "", denied
		}
		dial = r.Proxy
	}
	deadline := time.Now().Add(20 * time.Second)
	conn, err := net.DialTimeout("tcp", dial, 7*time.Second)
	if err != nil {
		return "", denied
	}
	defer conn.Close()
	if conn.SetDeadline(deadline) != nil {
		return "", denied
	}
	if r.Proxy != "" {
		if _, err = fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target); err != nil {
			return "", denied
		}
		br := bufio.NewReader(conn)
		res, e := http.ReadResponse(br, &http.Request{Method: "CONNECT"})
		if e != nil || res.StatusCode != 200 {
			return "", denied
		}
		conn = &buffered{conn, br}
	}
	cc, channels, requests, err := ssh.NewClientConn(conn, target, cfg)
	if err != nil {
		return "", denied
	}
	client := ssh.NewClient(cc, channels, requests)
	defer client.Close()
	s, err := client.NewSession()
	if err != nil {
		return "", denied
	}
	defer s.Close()
	body, _ := json.Marshal(map[string]any{"token": p[5], "ids": r.IDs, "tag": r.Tag})
	s.Stdin = bytes.NewReader(append(body, '\n'))
	out, err := s.StdoutPipe()
	if err != nil || s.Start("radar-read") != nil {
		return "", denied
	}
	const limit = 5 << 20
	b, err := io.ReadAll(io.LimitReader(out, limit+1))
	if err != nil || len(b) > limit || s.Wait() != nil || !json.Valid(b) {
		return "", denied
	}
	return string(b), nil
}

type buffered struct {
	net.Conn
	r *bufio.Reader
}

func (b *buffered) Read(p []byte) (int, error) { return b.r.Read(p) }
