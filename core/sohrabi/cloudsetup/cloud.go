// Package cloudsetup provisions one delegation in an explicitly scoped Cloudflare zone.
package cloudsetup

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"regexp"
	"strings"
	"time"
)

type zone struct{ ID, Name, Type string }
type record struct {
	Name    string `json:"name"`
	Type    string `json:"type"`
	Content string `json:"content"`
	Comment string `json:"comment,omitempty"`
	Proxied bool   `json:"proxied,omitempty"`
}
type api struct {
	ctx         context.Context
	token, base string
	client      *http.Client
}

func (a api) call(path string, body any, out any) error {
	method := "GET"
	var data []byte
	if body != nil {
		method = "POST"
		data, _ = json.Marshal(body)
	}
	req, err := http.NewRequestWithContext(a.ctx, method, a.base+path, bytes.NewReader(data))
	if err != nil {
		return errors.New("CF_REQUEST")
	}
	req.Header.Set("Authorization", "Bearer "+a.token)
	req.Header.Set("Content-Type", "application/json")
	resp, err := a.client.Do(req)
	if err != nil {
		return errors.New("CF_NETWORK")
	}
	defer resp.Body.Close()
	if resp.StatusCode == 429 {
		return errors.New("CF_LIMIT")
	}
	var env struct {
		Success bool
		Result  json.RawMessage
		Info    struct {
			Pages int `json:"total_pages"`
		} `json:"result_info"`
	}
	if resp.StatusCode/100 != 2 || json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&env) != nil || !env.Success {
		return errors.New("CF_ACCESS")
	}
	if env.Info.Pages > 1 {
		return errors.New("CF_SCOPE")
	}
	if out != nil && json.Unmarshal(env.Result, out) != nil {
		return errors.New("CF_RESPONSE")
	}
	return nil
}

func Configure(raw string) (string, error) {
	var in struct{ Token string }
	if json.Unmarshal([]byte(raw), &in) != nil || !regexp.MustCompile("^[a-zA-Z0-9._-]{24,512}$").MatchString(in.Token) {
		return "", errors.New("CF_TOKEN")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 32*time.Second)
	defer cancel()
	a := api{ctx, in.Token, "https://api.cloudflare.com/client/v4", &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	return a.setup()
}
func (a api) setup() (string, error) {
	var zones []zone
	if err := a.call("/zones?status=active&per_page=50", nil, &zones); err != nil {
		return "", err
	}
	if len(zones) != 1 || zones[0].Type != "full" || !regexp.MustCompile("^[a-f0-9]{32}$").MatchString(zones[0].ID) || !regexp.MustCompile("^[a-z0-9.-]+$").MatchString(zones[0].Name) {
		return "", errors.New("CF_SCOPE")
	}
	z := zones[0]
	base := "/zones/" + z.ID + "/dns_records"
	host := "sdns." + z.Name
	domain := "v." + z.Name
	var records []record
	if err := a.call(base+"?name="+host, nil, &records); err != nil {
		return "", err
	}
	if len(records) != 1 {
		return "", errors.New("CF_BOOT")
	}
	r := records[0]
	addr, err := netip.ParseAddr(r.Content)
	if err != nil || !addr.Is4() || addr.IsPrivate() || !addr.IsGlobalUnicast() || r.Name != host || r.Type != "A" || r.Proxied || !strings.HasPrefix(r.Comment, "sohrabi1:") {
		return "", errors.New("CF_BOOT")
	}
	blob, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(r.Comment, "sohrabi1:"))
	if err != nil || len(blob) != 60 {
		return "", errors.New("CF_BOOT")
	}
	digest := sha256.Sum256([]byte("sohrabi-dns-v1:" + a.token))
	block, _ := aes.NewCipher(digest[:])
	gcm, _ := cipher.NewGCM(block)
	key, err := gcm.Open(nil, blob[:12], blob[12:], []byte(z.ID+"|"+r.Content))
	if err != nil || len(key) != 32 {
		return "", errors.New("CF_KEY")
	}
	for i := 0; i < 2; i++ {
		var ns []record
		if err := a.call(base+"?name="+domain, nil, &ns); err != nil {
			return "", err
		}
		if len(ns) == 1 && ns[0].Name == domain && ns[0].Type == "NS" && strings.EqualFold(strings.TrimSuffix(ns[0].Content, "."), host) {
			b, _ := json.Marshal(map[string]string{"domain": domain, "key": string(key), "id": "cf-" + z.ID})
			return string(b), nil
		}
		if len(ns) != 0 || i == 1 {
			return "", errors.New("CF_CONFLICT")
		}
		if err := a.call(base, record{Name: domain, Type: "NS", Content: host}, nil); err != nil {
			return "", err
		}
	}
	return "", errors.New("CF_RESPONSE")
}
