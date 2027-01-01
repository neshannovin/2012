package engine

import (
	"strings"
	"testing"
)

func TestSubscriptionImportBudget(t *testing.T) {
	link := "vless://11111111-1111-4111-8111-111111111111@example.org:443?security=tls"
	list := "#" + strings.Repeat("x", 4<<20) + "\n" + link
	if got, err := ImportLinks(list); err != nil || len(got) != 1 {
		t.Fatalf("valid import above 4 MiB: count %d, err %v", len(got), err)
	}
	if _, err := ImportLinks(strings.Repeat("x", (8<<20)+1)); err == nil {
		t.Fatal("oversized import accepted")
	}
}
