package cloudsetup

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestSetup(t *testing.T) {
	token := strings.Repeat("x", 40)
	ns := []record{}
	writes := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			t.Error("missing auth")
		}
		var out any
		switch {
		case r.URL.Path == "/zones":
			out = []zone{{strings.Repeat("a", 32), "example.org", "full"}}
		case r.Method == "POST":
			var value record
			if json.NewDecoder(r.Body).Decode(&value) != nil || value.Type != "NS" || value.Name != "v.example.org" || value.Content != "sdns.example.org" {
				t.Error("bad write")
			}
			writes++
			ns = append(ns, value)
			out = value
		case r.URL.Query().Get("name") == "sdns.example.org":
			out = []record{{Name: "sdns.example.org", Type: "A", Content: "203.0.113.5", Comment: "sohrabi1:fcEH49FNUho2xU1tJwsejNDiyOSBb0AqNKcIH+oJNIf8/5mqZkz1AE+Vi2AyBxpOg4rFPN9fUnVupkzI"}}
		default:
			out = ns
		}
		json.NewEncoder(w).Encode(map[string]any{"success": true, "result": out})
	}))
	defer server.Close()
	a := api{context.Background(), token, server.URL, server.Client()}
	for i := 0; i < 2; i++ {
		result, err := a.setup()
		if err != nil || !strings.Contains(result, strings.Repeat("b", 32)) || writes != 1 {
			t.Fatal("setup", err, writes)
		}
	}
	ns[0].Content = "other.example.org"
	if _, err := a.setup(); err == nil || err.Error() != "CF_CONFLICT" || writes != 1 {
		t.Fatal("conflict not rejected")
	}
	token = strings.Repeat("z", 40)
	a.token = token
	if _, err := a.setup(); err == nil || err.Error() != "CF_KEY" || writes != 1 {
		t.Fatal("wrong key accepted")
	}
}
