package server

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// keysBody is the /v1/keys body for every key of d.
func (d *signer) keysBody() []byte {
	lines := map[string]string{}
	for n := range d.keys {
		lines[n] = authorizedLine(d.pub(n), d.name+"-"+n)
	}
	b, _ := json.Marshal(map[string]any{"keys": lines})
	return b
}

func (h *harness) updateKeys(d *signer) (int, []byte) {
	h.t.Helper()
	return h.doAs(d, "POST", "/v1/keys", d.keysBody())
}

func TestUpdateKeysAddAndDelete(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "16 Pro", "login", "git")
	b := newSigner(t, "desk", "yk-git")
	h.mustPair(a)
	h.mustPair(b)

	// Add a key.
	a.keys["git-work"] = p256(t)
	st, body := h.updateKeys(a)
	if st != 200 {
		t.Fatalf("add: %d %s", st, body)
	}
	var resp struct {
		OK   bool     `json:"ok"`
		Keys []string `json:"keys"`
	}
	if err := json.Unmarshal(body, &resp); err != nil || !resp.OK || strings.Join(resp.Keys, ",") != "git,git-work,login" {
		t.Fatalf("add reply: %s", body)
	}
	want := "16 Pro-git,16 Pro-git-work,16 Pro-login,desk-yk-git"
	if got := listNames(t, h); strings.Join(got, ",") != want {
		t.Fatalf("list after add: %v", got)
	}

	// Delete a key.
	delete(a.keys, "git")
	if st, body := h.updateKeys(a); st != 200 {
		t.Fatalf("delete: %d %s", st, body)
	}
	want = "16 Pro-git-work,16 Pro-login,desk-yk-git"
	if got := listNames(t, h); strings.Join(got, ",") != want {
		t.Fatalf("list after delete: %v", got)
	}

	// The device still authenticates after the swap, and so does the other one.
	h.pendingAs(a)
	h.pendingAs(b)

	// The change survives a restart.
	ds, err := loadDevices(filepath.Join(h.s.stateDir, "pairing.json"))
	if err != nil || len(ds) != 2 {
		t.Fatalf("load: %v", err)
	}
	var names []string
	for _, k := range ds[0].keys {
		names = append(names, k.name)
	}
	if ds[0].Device != "16 Pro" || strings.Join(names, ",") != "git-work,login" {
		t.Fatalf("saved keys: %s %v", ds[0].Device, names)
	}
	h2 := newHarnessDir(t, nil, h.s.stateDir)
	if got := listNames(t, h2); strings.Join(got, ",") != want {
		t.Fatalf("list after restart: %v", got)
	}
}

func TestUpdateKeysFailsRemovedRequests(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "16 Pro", "login", "git", "ssh-ca")
	b := newSigner(t, "desk", "yk-git")
	h.mustPair(a)
	h.mustPair(b)

	chGit := asyncSign(h.client(), a.pub("git"), []byte("g"))
	rGit := h.waitPendingAs(a)
	chLogin := asyncSign(h.client(), a.pub("login"), []byte("l"))
	var rLogin Request
	for _, r := range h.waitPendingN(a, 2) {
		if r.Key == "login" {
			rLogin = r
		}
	}
	chCA := asyncSign(h.client(), a.pub("ssh-ca"), []byte("c"))
	var rCA Request
	for _, r := range h.waitPendingN(a, 3) {
		if r.Key == "ssh-ca" {
			rCA = r
		}
	}

	// Delete git, give ssh-ca a new key, keep login.
	delete(a.keys, "git")
	a.keys["ssh-ca"] = p256(t)
	if st, body := h.updateKeys(a); st != 200 {
		t.Fatalf("update: %d %s", st, body)
	}
	if waitResult(t, chGit).err == nil || waitResult(t, chCA).err == nil {
		t.Fatal("a request for a removed or changed key survived")
	}
	h.s.mu.Lock()
	for _, id := range []string{rGit.ID, rCA.ID} {
		r := h.s.reqs[id]
		if r.State != StateFailed || r.Result == nil || *r.Result != "key removed" {
			h.s.mu.Unlock()
			t.Fatalf("request %s: %s", r.Key, r.State)
		}
	}
	if h.s.reqs[rLogin.ID].State != StatePending {
		h.s.mu.Unlock()
		t.Fatal("a request for a kept key was failed")
	}
	h.s.mu.Unlock()

	// The kept requests still complete.
	if st, body := h.answerAs(a, rLogin.ID, true, sigBlob(t, a.keys["login"], []byte("l"))); st != 200 {
		t.Fatalf("login answer: %d %s", st, body)
	}
	if res := waitResult(t, chLogin); res.err != nil {
		t.Fatalf("login sign: %v", res.err)
	}
	// The other device is untouched.
	if got := listNames(t, h); strings.Join(got, ",") != "16 Pro-login,16 Pro-ssh-ca,desk-yk-git" {
		t.Fatalf("list: %v", got)
	}
	h.pendingAs(b)
}

// waitPendingN waits until d has n pending requests.
func (h *harness) waitPendingN(d *signer, n int) []Request {
	h.t.Helper()
	for i := 0; i < 300; i++ {
		if rs := h.pendingAs(d); len(rs) >= n {
			return rs
		}
		time.Sleep(10 * time.Millisecond)
	}
	h.t.Fatalf("no %d pending requests for %s", n, d.name)
	return nil
}

func TestUpdateKeysRefusals(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "16 Pro", "login", "git")
	b := newSigner(t, "desk", "yk-git")
	h.mustPair(a)
	h.mustPair(b)
	path := filepath.Join(h.s.stateDir, "pairing.json")
	before, _ := os.ReadFile(path)
	unchanged := func(what string) {
		t.Helper()
		after, _ := os.ReadFile(path)
		if !bytes.Equal(before, after) {
			t.Fatalf("%s changed pairing.json", what)
		}
		if got := listNames(t, h); strings.Join(got, ",") != "16 Pro-git,16 Pro-login,desk-yk-git" {
			t.Fatalf("%s changed the list: %v", what, got)
		}
	}

	// A name held by another device.
	a.keys["yk-git"] = p256(t)
	if st, body := h.updateKeys(a); st != 409 || !strings.Contains(string(body), "held by another device") {
		t.Fatalf("name collision: %d %s", st, body)
	}
	unchanged("a name collision")
	delete(a.keys, "yk-git")

	// A blob held by another device.
	a.keys["git-desk"] = b.keys["yk-git"]
	if st, body := h.updateKeys(a); st != 409 {
		t.Fatalf("blob collision: %d %s", st, body)
	}
	unchanged("a blob collision")
	delete(a.keys, "git-desk")

	// Zero keys, a bad name, the same key twice, bad JSON.
	for _, body := range []string{
		`{"keys":{}}`,
		`{}`,
		`{"keys":{"Bad Name":"` + authorizedLine(a.pub("git"), "x") + `"}}`,
		`{"keys":{"git":"` + authorizedLine(a.pub("git"), "x") + `","git-2":"` + authorizedLine(a.pub("git"), "y") + `"}}`,
		`{"keys":{"git":"ssh-ed25519 AAAA"}}`,
		`{"keys":`,
		`{"keys":{"git":"x"},"extra":1}`,
	} {
		if st, resp := h.doAs(a, "POST", "/v1/keys", []byte(body)); st != 400 {
			t.Fatalf("body %s: %d %s", body, st, resp)
		}
	}
	unchanged("a bad body")

	// An unsigned call, and a GET.
	if st, _ := h.raw("POST", "/v1/keys", a.keysBody(), nil); st != 401 {
		t.Fatalf("unsigned: %d", st)
	}
	if st, _ := h.doAs(a, "GET", "/v1/keys", nil); st != 405 {
		t.Fatalf("GET: %d", st)
	}
	unchanged("an unsigned call")
}

func TestUpdateKeysPrunesPresence(t *testing.T) {
	h, _, desk := pickSetup(t)
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git","mac-git"]}`); st != 200 {
		t.Fatal("report")
	}
	if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
		t.Fatalf("before: %q", n)
	}
	// The desk deletes yk-git and keeps mac-git.
	delete(desk.keys, "yk-git")
	if st, body := h.updateKeys(desk); st != 200 {
		t.Fatalf("update: %d %s", st, body)
	}
	h.s.mu.Lock()
	var p presence
	n := len(h.s.presence)
	for d, x := range h.s.presence {
		if !h.s.hasDeviceLocked(d) {
			h.s.mu.Unlock()
			t.Fatal("the report stayed on the old device")
		}
		p = x
	}
	h.s.mu.Unlock()
	if n != 1 || !p.active || strings.Join(p.keys, ",") != "mac-git" {
		t.Fatalf("presence after update: %d %+v", n, p)
	}
	// The report still counts for the kept key.
	if n, _ := h.pickName("mac-git,git"); n != "mac-git" {
		t.Fatalf("after update: %q", n)
	}
	if n, _ := h.pickName("yk-git,git"); n != "git" {
		t.Fatalf("removed key picked: %q", n)
	}
}

func TestUpdateKeysAddedKeyDropsPresence(t *testing.T) {
	h, _, desk := pickSetup(t)
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git","mac-git"]}`); st != 200 {
		t.Fatal("report")
	}
	// The desk adds a key. The old report does not list it, so the report must go, or it
	// would hold the new key back from sign-any until the next report.
	desk.keys["mac-git-oss"] = p256(t)
	if st, body := h.updateKeys(desk); st != 200 {
		t.Fatalf("update: %d %s", st, body)
	}
	h.s.mu.Lock()
	n := len(h.s.presence)
	var d *Device
	for _, x := range h.s.devices {
		if x.findName("mac-git-oss") != nil {
			d = x
		}
	}
	ok := d != nil && h.s.mayAskLocked(d, "mac-git-oss", time.Now())
	h.s.mu.Unlock()
	if n != 0 || !ok {
		t.Fatalf("presence after an added key: %d reports, may ask %v", n, ok)
	}
}
