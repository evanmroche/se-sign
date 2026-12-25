package server

import (
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// rawAgent sends one agent message on a new connection and returns the reply.
func (h *harness) rawAgent(msg []byte) []byte {
	h.t.Helper()
	return h.rawAgentWait(msg, 5*time.Second)
}

// rawAgentWait is rawAgent with its own deadline. It may run outside the test goroutine.
func (h *harness) rawAgentWait(msg []byte, wait time.Duration) []byte {
	c, err := net.Dial("unix", h.sock)
	if err != nil {
		h.t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	if _, err := c.Write(append(sshwire.AppendUint32(nil, uint32(len(msg))), msg...)); err != nil {
		h.t.Fatal(err)
	}
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		h.t.Fatal(err)
	}
	b := make([]byte, binary.BigEndian.Uint32(lb[:]))
	if _, err := io.ReadFull(c, b); err != nil {
		h.t.Fatal(err)
	}
	return b
}

// active reports whether a device holds key and says that its owner is there and can use it.
func (h *harness) active(key string) bool {
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	for _, d := range h.s.devices {
		if d.findName(key) != nil && h.s.activeLocked(d, key, h.s.Now()) {
			return true
		}
	}
	return false
}

func (h *harness) presenceAs(d *signer, body string) (int, []byte) {
	h.t.Helper()
	return h.doAs(d, "POST", "/v1/presence", []byte(body))
}

// pairTwo pairs the phone (git, login) and the desk (yk-git, yk-login, mac-git).
func pairTwo(t *testing.T) (*harness, *signer, *signer) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "git", "login")
	desk := newSigner(t, "desk", "yk-git", "yk-login", "mac-git")
	h.mustPair(phone)
	h.mustPair(desk)
	return h, phone, desk
}

func TestPresenceValidation(t *testing.T) {
	h, phone, desk := pairTwo(t)
	cases := map[string]string{
		"not JSON":       `{`,
		"missing active": `{"keys":[]}`,
		"missing keys":   `{"active":true}`,
		"unknown field":  `{"active":true,"keys":[],"x":1}`,
		"trailing":       `{"active":true,"keys":[]} {}`,
		"duplicate":      `{"active":true,"keys":["yk-git","yk-git"]}`,
		"too many":       `{"active":true,"keys":["a","b","c","d","e","f","g","h","i","j","k","l","m","n","o","p","q"]}`,
	}
	for name, body := range cases {
		if st, b := h.presenceAs(desk, body); st != 400 {
			t.Errorf("%s: %d %s", name, st, b)
		}
	}
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["yk-git","mac-git"]}`); st != 200 || string(b) != `{"ok":true}` {
		t.Fatalf("good report: %d %s", st, b)
	}
	if st, _ := h.presenceAs(phone, `{"active":false,"keys":[]}`); st != 200 {
		t.Fatalf("phone report: %d", st)
	}
	// No auth, a wrong key, and GET are refused.
	if st, _ := h.raw("POST", "/v1/presence", []byte(`{"active":true,"keys":[]}`), nil); st != 401 {
		t.Fatalf("no auth: %d", st)
	}
	stranger := newSigner(t, "stranger", "yk-git")
	if st, _ := h.presenceAs(stranger, `{"active":true,"keys":["yk-git"]}`); st != 401 {
		t.Fatalf("unpaired device: %d", st)
	}
	if st, _ := h.doAs(desk, "GET", "/v1/presence", nil); st != 405 {
		t.Fatalf("GET: %d", st)
	}
}

func TestActiveByPresence(t *testing.T) {
	h, _, desk := pairTwo(t)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	report := func(body string) {
		t.Helper()
		if st, b := h.presenceAs(desk, body); st != 200 {
			t.Fatalf("report: %d %s", st, b)
		}
	}
	check := func(what string, want bool) {
		t.Helper()
		if h.active("yk-git") != want {
			t.Errorf("%s: want active %v", what, want)
		}
	}
	check("no report", false)
	report(`{"active":true,"keys":["yk-git","yk-login"]}`)
	check("active", true)
	if h.active("mac-git") {
		t.Error("a key that the report does not list is active")
	}
	// Exactly 20 seconds old is still fresh. Older is inactive.
	now = base.Add(20 * time.Second)
	check("20s", true)
	now = base.Add(21 * time.Second)
	check("stale", false)
	report(`{"active":false,"keys":["yk-git"]}`)
	check("idle", false)
	report(`{"active":true,"keys":["mac-git"]}`)
	check("the YubiKey is out", false)
}

func TestPresenceDroppedOnPairChange(t *testing.T) {
	h, _, desk := pairTwo(t)
	report := func() {
		t.Helper()
		if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
			t.Fatal("report")
		}
		if !h.active("yk-git") {
			t.Fatal("after report: not active")
		}
	}
	report()
	// A token update keeps the report.
	if st, b := h.doAs(desk, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatalf("token: %d %s", st, b)
	}
	if !h.active("yk-git") {
		t.Fatal("after token: not active")
	}
	// A re-pair drops it.
	h.mustPair(desk)
	if h.active("yk-git") {
		t.Fatal("after re-pair: active")
	}
	report()
	// Unpairing the desk drops it.
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatal(err)
	}
	h.s.mu.Lock()
	left := len(h.s.presence)
	h.s.mu.Unlock()
	if left != 0 {
		t.Fatalf("%d reports left after unpair", left)
	}
}

func TestPayloadAndPresenceAgeByWallClock(t *testing.T) {
	h, _, desk := pairTwo(t)
	st := &agentConn{}
	h.s.storePayload(st, sshwire.AppendString(nil, []byte("p")))
	h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`)
	for _, e := range h.s.payloads[0] {
		if e.expires != e.expires.Round(0) {
			t.Error("the payload expiry has a monotonic reading")
		}
	}
	for _, p := range h.s.presence {
		if p.at != p.at.Round(0) {
			t.Error("the presence time has a monotonic reading")
		}
	}
	if len(h.s.payloads[0]) != 1 || len(h.s.presence) != 1 {
		t.Fatal("nothing stored")
	}
}

func TestPresenceIgnoresUnknownNames(t *testing.T) {
	h, _, desk := pairTwo(t)
	// "new" is a key this relay does not have yet. "git" is a key of the phone.
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["new","git","yk-git"]}`); st != 200 {
		t.Fatalf("report: %d %s", st, b)
	}
	if !h.active("yk-git") {
		t.Fatal("the known name did not count")
	}
	for _, p := range h.s.presence {
		if len(p.keys) != 1 || p.keys[0] != "yk-git" {
			t.Fatalf("stored %v", p.keys)
		}
	}
}
