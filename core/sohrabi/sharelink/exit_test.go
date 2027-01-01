package sharelink

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/pem"
	"testing"

	"golang.org/x/crypto/ssh"
)

func TestPrivateWebExit(t *testing.T) {
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	client, err := ssh.MarshalPrivateKey(key, "test")
	if err != nil {
		t.Fatal(err)
	}
	host, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	enc := base64.RawURLEncoding.EncodeToString
	uri := "sohrabissh://example.org:22?pin=" + enc(host.Marshal()) + "&key=" + enc(pem.EncodeToMemory(client))
	n, err := Parse(uri)
	if err != nil || usesMihomo(n.Kind) || n.Port != 22 {
		t.Fatal("invalid profile")
	}
	if _, err := ssh.ParsePrivateKey([]byte(n.Password)); err != nil {
		t.Fatal(err)
	}
	if _, _, _, _, err := ssh.ParseAuthorizedKey([]byte(n.PublicKey)); err != nil {
		t.Fatal(err)
	}
	if _, err := Parse("sohrabissh://example.org:22?key=bad"); err == nil {
		t.Fatal("accepted missing host pin")
	}
}
