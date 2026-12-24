package server

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// badComments are comments that no app writes: shell text, and the name of another key.
var badComments = map[string]string{
	"shell text":         `x'; touch PWNED; : ' iphone-agent-sign-git`,
	"a space":            "my key",
	"a control sequence": "\x1b[2J",
	"another key":        "iphone-agent-sign-ca",
	"too long":           strings.Repeat("a", 65),
}

func TestBadCommentIsRefused(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "phone", "git")
	h.mustPair(a)
	for what, c := range badComments {
		keys := map[string]string{"git": authorizedLine(a.pub("git"), c)}
		_, code := h.newLink()
		if st, body := h.raw("POST", "/v1/pair", h.pairBodyKeys(code, keys), nil); st != 400 || !strings.Contains(string(body), "comment") {
			t.Errorf("pair with %s: %d %s", what, st, body)
		}
		b, _ := json.Marshal(map[string]any{"keys": keys})
		if st, body := h.doAs(a, "POST", "/v1/keys", b); st != 400 || !strings.Contains(string(body), "comment") {
			t.Errorf("update with %s: %d %s", what, st, body)
		}
	}
	if got := listNames(t, h); strings.Join(got, ",") != "phone-git" {
		t.Fatalf("list: %q", got)
	}
}

// A pairing.json from an older relay can hold any comment. It must load, and the agent must
// not serve that comment.
func TestBadCommentInOldPairing(t *testing.T) {
	for what, c := range badComments {
		h := newHarness(t, nil)
		a := newSigner(t, "phone", "git")
		h.mustPair(a)
		path := filepath.Join(h.s.stateDir, "pairing.json")
		b, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		var f pairingFile
		if err := json.Unmarshal(b, &f); err != nil {
			t.Fatal(err)
		}
		f.Devices[0].Keys["git"] = authorizedLine(a.pub("git"), c)
		if err := saveDevices(path, f.Devices); err != nil {
			t.Fatal(err)
		}
		h2 := newHarnessDir(t, nil, h.s.stateDir)
		if got := listNames(t, h2); strings.Join(got, ",") != "key-git" {
			t.Errorf("%s: list %q", what, got)
		}
	}
}

func TestCommentRule(t *testing.T) {
	for _, c := range []struct {
		name, comment string
		ok            bool
	}{
		{"git", "iphone-agent-sign-git", true},
		{"ssh-ca", "iphone-agent-sign-ca", true},
		{"git-work", "iphone-agent-sign-git-work", true},
		{"yk-git", "yubikey-yk-git", true},
		{"git", "", true},
		{"git", "me@host_1.lan", true},
		{"ca", "iphone-agent-sign-ca", false},
		{"yk-git", "iphone-agent-sign-git", false},
		{"yk-git", "a iphone-agent-sign-yk-git", false},
	} {
		if got := commentOK(c.name, c.comment); got != c.ok {
			t.Errorf("%s with %q: %v", c.name, c.comment, got)
		}
	}
}
