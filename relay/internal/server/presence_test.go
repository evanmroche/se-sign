package server

import (
	"bytes"
	"encoding/binary"
	"io"
	"net"
	"strings"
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

// pickRaw asks the relay to pick from the candidate list and returns the reply.
func (h *harness) pickRaw(list string) []byte {
	h.t.Helper()
	msg := sshwire.AppendString([]byte{agentExtension}, []byte(extPick))
	msg = sshwire.AppendString(msg, []byte(list))
	return h.rawAgent(msg)
}

// pickName returns the picked key name and blob, or "" on FAILURE.
func (h *harness) pickName(list string) (string, []byte) {
	h.t.Helper()
	b := h.pickRaw(list)
	if len(b) == 1 && b[0] == agentFailure {
		return "", nil
	}
	if b[0] != agentSuccess {
		h.t.Fatalf("pick reply %x", b)
	}
	r := sshwire.NewReader(b[1:])
	name := r.String()
	blob := r.String()
	if err := r.Done(); err != nil {
		h.t.Fatalf("pick reply %x: %v", b, err)
	}
	return string(name), blob
}

func (h *harness) presenceAs(d *signer, body string) (int, []byte) {
	h.t.Helper()
	return h.doAs(d, "POST", "/v1/presence", []byte(body))
}

// pickSetup pairs the phone (git, login) and the desk (yk-git, yk-login, mac-git).
func pickSetup(t *testing.T) (*harness, *signer, *signer) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "git", "login")
	desk := newSigner(t, "desk", "yk-git", "yk-login", "mac-git")
	h.mustPair(phone)
	h.mustPair(desk)
	return h, phone, desk
}

func TestPresenceValidation(t *testing.T) {
	h, phone, desk := pickSetup(t)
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

func TestPickByPresence(t *testing.T) {
	h, phone, desk := pickSetup(t)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }

	// No report: the fallback, the last candidate.
	if n, blob := h.pickName("yk-git,git"); n != "git" || !bytes.Equal(blob, phone.pub("git").Marshal()) {
		t.Fatalf("no report: %q", n)
	}
	// The desk is active and lists yk-git.
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["yk-git","yk-login"]}`); st != 200 {
		t.Fatalf("report: %d %s", st, b)
	}
	if n, blob := h.pickName("yk-git,git"); n != "yk-git" || !bytes.Equal(blob, desk.pub("yk-git").Marshal()) {
		t.Fatalf("active: %q", n)
	}
	// The first candidate wins even if a later one is active too.
	if n, _ := h.pickName("yk-login,yk-git,git"); n != "yk-login" {
		t.Fatalf("order: %q", n)
	}
	// A key the report does not list is not picked.
	if n, _ := h.pickName("mac-git,git"); n != "git" {
		t.Fatalf("unlisted key: %q", n)
	}
	// Exactly 20 seconds old is still fresh. Older is inactive.
	now = base.Add(20 * time.Second)
	if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
		t.Fatalf("20s: %q", n)
	}
	now = base.Add(21 * time.Second)
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("stale: %q", n)
	}
	// An idle desk.
	if st, _ := h.presenceAs(desk, `{"active":false,"keys":["yk-git"]}`); st != 200 {
		t.Fatal("idle report")
	}
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("idle: %q", n)
	}
	// Active, but the YubiKey is out of the agent.
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["mac-git"]}`); st != 200 {
		t.Fatal("no yubikey report")
	}
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("no yubikey: %q", n)
	}
	// Unknown names are skipped, for the fallback too.
	if n, _ := h.pickName("yk-git,git,nope"); n != "git" {
		t.Fatalf("unknown last: %q", n)
	}
	if n, _ := h.pickName("nope,mac-git"); n != "mac-git" {
		t.Fatalf("unknown first: %q", n)
	}
	// No valid candidate, or bad contents: FAILURE.
	for _, list := range []string{"nope", "nope,other", "", "a,,b", "Git", "yk-git,git,", "a b",
		"a,b,c,d,e,f,g,h,i", strings.Repeat("a", 33)} {
		if n, _ := h.pickName(list); n != "" {
			t.Errorf("%q picked %q", list, n)
		}
	}
	// Trailing bytes after the string: FAILURE.
	msg := sshwire.AppendString([]byte{agentExtension}, []byte(extPick))
	msg = sshwire.AppendString(msg, []byte("git"))
	if b := h.rawAgent(append(msg, 0)); len(b) != 1 || b[0] != agentFailure {
		t.Fatalf("trailing: %x", b)
	}

	// The exact reply bytes.
	b := h.pickRaw("git")
	want := sshwire.AppendString([]byte{agentSuccess}, []byte("git"))
	want = sshwire.AppendString(want, phone.pub("git").Marshal())
	if !bytes.Equal(b, want) {
		t.Fatalf("reply %x, want %x", b, want)
	}
	// A pick makes no request.
	if rs := h.pendingAs(phone); len(rs) != 0 {
		t.Fatalf("pick made %d requests", len(rs))
	}
	logs := h.logs.String()
	if !strings.Contains(logs, "candidates=yk-git,git chosen=git reason=fallback") ||
		!strings.Contains(logs, "candidates=yk-git,git chosen=yk-git reason=active") {
		t.Fatalf("log: %s", logs)
	}
}

func TestPresenceDroppedOnPairChange(t *testing.T) {
	h, _, desk := pickSetup(t)
	report := func() {
		t.Helper()
		if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
			t.Fatal("report")
		}
		if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
			t.Fatalf("after report: %q", n)
		}
	}
	report()
	// A token update keeps the report.
	if st, b := h.doAs(desk, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatalf("token: %d %s", st, b)
	}
	if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
		t.Fatalf("after token: %q", n)
	}
	// A re-pair drops it.
	h.mustPair(desk)
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("after re-pair: %q", n)
	}
	report()
	// Unpairing the desk drops it, and its keys are no longer candidates.
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatal(err)
	}
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("after unpair: %q", n)
	}
	h.s.mu.Lock()
	left := len(h.s.presence)
	h.s.mu.Unlock()
	if left != 0 {
		t.Fatalf("%d reports left after unpair", left)
	}
	if n, _ := h.pickName("yk-git"); n != "" {
		t.Fatalf("unpaired key picked: %q", n)
	}
}

func TestPayloadAndPresenceAgeByWallClock(t *testing.T) {
	h, _, desk := pickSetup(t)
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
	h, _, desk := pickSetup(t)
	// "new" is a key this relay does not have yet. "git" is a key of the phone.
	if st, b := h.presenceAs(desk, `{"active":true,"keys":["new","git","yk-git"]}`); st != 200 {
		t.Fatalf("report: %d %s", st, b)
	}
	if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
		t.Fatalf("picked %q, so the known name did not count", n)
	}
	for _, p := range h.s.presence {
		if len(p.keys) != 1 || p.keys[0] != "yk-git" {
			t.Fatalf("stored %v", p.keys)
		}
	}
}
