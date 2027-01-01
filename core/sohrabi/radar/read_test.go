package radar

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestRestrictedRead(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	_, hostKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	host, err := ssh.NewSignerFromKey(hostKey)
	if err != nil {
		t.Fatal(err)
	}
	_, appKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	app, err := ssh.NewSignerFromKey(appKey)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &ssh.ServerConfig{PublicKeyCallback: func(m ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if m.User() != "sohrabiview" || !bytes.Equal(k.Marshal(), app.PublicKey().Marshal()) {
			return nil, denied
		}
		return nil, nil
	}}
	cfg.AddHostKey(host)
	go func() {
		conn, e := listener.Accept()
		if e != nil {
			return
		}
		defer conn.Close()
		conn.SetDeadline(time.Now().Add(5 * time.Second))
		_, chans, reqs, e := ssh.NewServerConn(conn, cfg)
		if e != nil {
			return
		}
		go ssh.DiscardRequests(reqs)
		ch := <-chans
		if ch == nil || ch.ChannelType() != "session" {
			return
		}
		stream, cmds, e := ch.Accept()
		if e != nil {
			return
		}
		defer stream.Close()
		cmd := <-cmds
		var args struct{ Command string }
		if cmd == nil || cmd.Type != "exec" || ssh.Unmarshal(cmd.Payload, &args) != nil || args.Command != "radar-read" {
			return
		}
		cmd.Reply(true, nil)
		var body map[string]any
		if json.NewDecoder(stream).Decode(&body) != nil || body["token"] != "fixture" || body["code"] != nil {
			return
		}
		stream.Write([]byte(`{"status":304}`))
		stream.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
	}()
	code := fmt.Sprintf("SR2|127.0.0.1|%d|%s|%s|fixture", listener.Addr().(*net.TCPAddr).Port, ssh.FingerprintSHA256(host.PublicKey()), hex.EncodeToString(appKey.Seed()))
	raw, _ := json.Marshal(map[string]string{"code": code})
	if got, err := Read(string(raw)); err != nil || got != `{"status":304}` {
		t.Fatalf("read failed: %v", err)
	}
}
