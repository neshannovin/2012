package sharelink

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"sohrabi-core/sohrabi/httpproxy"
)

// Loopback-only fixture. No user credentials or external destinations.
func TestDirectReconnect(t *testing.T) {
	makeKey := func() (ssh.Signer, []byte) {
		_, key, e := ed25519.GenerateKey(rand.Reader)
		if e != nil {
			t.Fatal(e)
		}
		signer, e := ssh.NewSignerFromKey(key)
		if e != nil {
			t.Fatal(e)
		}
		block, e := ssh.MarshalPrivateKey(key, "test")
		if e != nil {
			t.Fatal(e)
		}
		return signer, pem.EncodeToMemory(block)
	}
	server, _ := makeKey()
	user, key := makeKey()
	other, badKey := makeKey()
	cfg := &ssh.ServerConfig{PublicKeyCallback: func(meta ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if meta.User() != "sohrabiexit" || !bytes.Equal(k.Marshal(), user.PublicKey().Marshal()) {
			return nil, errors.New("denied")
		}
		return nil, nil
	}}
	cfg.AddHostKey(server)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	var count atomic.Int32
	go func() {
		for {
			conn, e := ln.Accept()
			if e != nil {
				return
			}
			go func() {
				defer conn.Close()
				conn.SetDeadline(time.Now().Add(15 * time.Second))
				c, channels, requests, e := ssh.NewServerConn(conn, cfg)
				if e != nil {
					return
				}
				count.Add(1)
				defer c.Close()
				go ssh.DiscardRequests(requests)
				for ch := range channels {
					if ch.ChannelType() != "direct-tcpip" {
						ch.Reject(ssh.UnknownChannelType, "")
						continue
					}
					channel, req, e := ch.Accept()
					if e != nil {
						return
					}
					go ssh.DiscardRequests(req)
					go func() { defer channel.Close(); io.Copy(channel, channel) }()
				}
			}()
		}
	}()
	link := func(host ssh.PublicKey, priv []byte) string {
		enc := base64.RawURLEncoding.EncodeToString
		return "sohrabissh://" + ln.Addr().String() + "?pin=" + enc(host.Marshal()) + "&key=" + enc(priv)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	for uri, want := range map[string]string{link(other.PublicKey(), key): "SSH_PIN", link(server.PublicKey(), badKey): "SSH_AUTH"} {
		n, e := Parse(uri)
		if e != nil {
			t.Fatal(e)
		}
		c, e := openPrivateSSH(ctx, n)
		if c != nil {
			c.Close()
		}
		if e == nil || e.Error() != want {
			t.Fatalf("expected %s got %v", want, e)
		}
	}
	data := t.TempDir()
	port, e := freeSidecarPort(false)
	if e != nil {
		t.Fatal(e)
	}
	for cycle := 1; cycle <= 2; cycle++ {
		sess, e := Start(ctx, link(server.PublicKey(), key), RuntimeOptions{DataDir: data, SocksPort: port, BlockIPv6: true, BlockSTUN: true})
		if e != nil {
			t.Fatal(e)
		}
		for range 2 {
			c, e := httpproxy.DialSOCKS5(ctx, sess.SocksAddr(), "example.org:443", "", "")
			if e != nil {
				sess.Close()
				t.Fatal(e)
			}
			c.SetDeadline(time.Now().Add(4 * time.Second))
			payload := []byte("verified loopback")
			_, e = c.Write(payload)
			if e != nil {
				t.Fatal(e)
			}
			out := make([]byte, len(payload))
			_, e = io.ReadFull(c, out)
			c.Close()
			if e != nil || !bytes.Equal(out, payload) {
				sess.Close()
				t.Fatalf("direct forwarding failed %v", e)
			}
		}
		sess.Close()
		if count.Load() != int32(cycle) {
			t.Fatal("SSH login repeated")
		}
	}
}
