package httpproxy

import "testing"

func TestWebScope(t *testing.T) {
	for _, a := range []string{"www.google.com:443", "youtube.com:443", "a.googlevideo.com:443"} {
		if webHost(a) == "" {
			t.Fatal(a)
		}
		if got := new(Server).webAddress(a); got != a {
			t.Fatal("changed original mode")
		}
	}
	for _, a := range []string{"notgoogle.com:443", "youtube.com.example.org:443", "google.com:80", "example.org:443", "127.0.0.1:443"} {
		if webHost(a) != "" {
			t.Fatal(a)
		}
	}
}
