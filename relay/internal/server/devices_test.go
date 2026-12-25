package server

import (
	"bufio"
	"bytes"
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// signer is one test signer device: a transport key and named keys.
type signer struct {
	name      string
	token     string
	env       string
	transport *ecdsa.PrivateKey
	keys      map[string]*ecdsa.PrivateKey
}

func newSigner(t *testing.T, name string, keyNames ...string) *signer {
	d := &signer{name: name, token: "abcd", env: "development", transport: p256(t), keys: map[string]*ecdsa.PrivateKey{}}
	for _, n := range keyNames {
		d.keys[n] = p256(t)
	}
	return d
}

func (d *signer) pub(n string) ssh.PublicKey {
	p, _ := ssh.NewPublicKey(&d.keys[n].PublicKey)
	return p
}

// comment is the comment of the key n. A comment holds no space.
func (d *signer) comment(n string) string { return strings.ReplaceAll(d.name, " ", "-") + "-" + n }

func (d *signer) body(code string) []byte {
	lines := map[string]string{}
	for n := range d.keys {
		lines[n] = authorizedLine(d.pub(n), d.comment(n))
	}
	b, _ := json.Marshal(map[string]any{
		"code":          code,
		"device":        d.name,
		"apns_token":    d.token,
		"apns_env":      d.env,
		"transport_key": x963(&d.transport.PublicKey),
		"keys":          lines,
	})
	return b
}

// pairSigner pairs d with a new code and returns the status and body.
func (h *harness) pairSigner(d *signer) (int, []byte) {
	h.t.Helper()
	key, code := h.newLink()
	h.relayPub = key
	return h.raw("POST", "/v1/pair", d.body(code), nil)
}

func (h *harness) mustPair(d *signer) {
	h.t.Helper()
	if st, b := h.pairSigner(d); st != 200 {
		h.t.Fatalf("pair %s: %d %s", d.name, st, b)
	}
}

func (h *harness) doAs(d *signer, method, path string, body []byte) (int, []byte) {
	h.t.Helper()
	return h.raw(method, path, body, h.headers(method, path, body, authOpts{key: d.transport}))
}

func (h *harness) pendingAs(d *signer) []Request {
	h.t.Helper()
	st, b := h.doAs(d, "GET", "/v1/requests", nil)
	if st != 200 {
		h.t.Fatalf("list as %s: %d %s", d.name, st, b)
	}
	var r struct{ Requests []Request }
	json.Unmarshal(b, &r)
	return r.Requests
}

func (h *harness) waitPendingAs(d *signer) Request {
	h.t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if rs := h.pendingAs(d); len(rs) > 0 {
			return rs[0]
		}
		time.Sleep(10 * time.Millisecond)
	}
	h.t.Fatalf("no pending request for %s", d.name)
	return Request{}
}

func (h *harness) answerAs(d *signer, id string, approve bool, sig string) (int, []byte) {
	h.t.Helper()
	m := map[string]any{"approve": approve}
	if approve {
		m["signature"] = sig
	}
	b, _ := json.Marshal(m)
	return h.doAs(d, "POST", "/v1/requests/"+id+"/answer", b)
}

func listNames(t *testing.T, h *harness) []string {
	t.Helper()
	keys, err := h.client().List()
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, k := range keys {
		out = append(out, k.Comment)
	}
	return out
}

func TestTwoDevices(t *testing.T) {
	h := newHarness(t, nil)
	fp := &fakePusher{ch: make(chan string, 4)}
	h.s.Push = fp
	a := newSigner(t, "16 Pro", "login", "git", "ssh-ca")
	b := newSigner(t, "desk", "yk-git", "yk-login")
	b.token, b.env = "beef", "production"
	h.mustPair(a)
	h.mustPair(b)

	// Every key of every device, sorted by name.
	want := []string{"16-Pro-git", "16-Pro-login", "16-Pro-ssh-ca", "desk-yk-git", "desk-yk-login"}
	if got := listNames(t, h); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("list: %v", got)
	}

	// A git signature with yk-git goes to the desk only.
	c := h.client()
	payload := []byte("tree 1234\nauthor A <a@b> 1 +0000\n\nDesk commit\n")
	if _, err := c.Extension(extPayload, ssh.Marshal(struct{ P []byte }{payload})); err != nil {
		t.Fatal(err)
	}
	data := sshsigData(payload)
	ch := asyncSign(c, b.pub("yk-git"), data)
	r := h.waitPendingAs(b)
	if r.Key != "yk-git" || r.Device != "desk" || r.Payload == nil || *r.Payload != base64.StdEncoding.EncodeToString(payload) {
		t.Fatalf("desk request: %+v", r)
	}
	select {
	case got := <-fp.ch:
		if got != "production beef "+r.ID+" "+h.s.RK() {
			t.Fatalf("push went to %q", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("no push")
	}
	if rs := h.pendingAs(a); len(rs) != 0 {
		t.Fatalf("the phone sees the desk's request: %+v", rs)
	}
	if st, _ := h.doAs(a, "GET", "/v1/requests/"+r.ID, nil); st != 404 {
		t.Fatalf("phone GET of the desk's request: %d", st)
	}
	if st, _ := h.answerAs(a, r.ID, false, ""); st != 404 {
		t.Fatalf("phone answer on the desk's request: %d", st)
	}
	if st, _ := h.answerAs(a, r.ID, true, sigBlob(t, b.keys["yk-git"], data)); st != 404 {
		t.Fatalf("phone approval on the desk's request: %d", st)
	}
	if st, body := h.answerAs(b, r.ID, true, sigBlob(t, b.keys["yk-git"], data)); st != 200 {
		t.Fatalf("desk answer: %d %s", st, body)
	}
	if res := waitResult(t, ch); res.err != nil || b.pub("yk-git").Verify(data, res.sig) != nil {
		t.Fatalf("desk sign: %v", res.err)
	}
	if st, _ := h.doAs(b, "GET", "/v1/requests/"+r.ID, nil); st != 200 {
		t.Fatalf("desk GET of its own request: %d", st)
	}

	// A login goes to the phone only, and its push uses the phone's token.
	ch = asyncSign(c, a.pub("login"), []byte("l"))
	r = h.waitPendingAs(a)
	if r.Device != "16 Pro" || r.Key != "login" {
		t.Fatalf("phone request: %+v", r)
	}
	got := <-fp.ch
	for strings.HasPrefix(got, "clear ") { // the clear push of the desk's ended request
		got = <-fp.ch
	}
	if got != "development abcd "+r.ID+" "+h.s.RK() {
		t.Fatalf("push went to %q", got)
	}
	if rs := h.pendingAs(b); len(rs) != 0 {
		t.Fatal("the desk sees the phone's request")
	}
	h.answerAs(a, r.ID, false, "")
	waitResult(t, ch)

	// A token update changes only the device that signed it.
	if st, _ := h.doAs(b, "POST", "/v1/token", []byte(`{"apns_token":"cafe","apns_env":"production"}`)); st != 200 {
		t.Fatal("desk token update refused")
	}
	ds, err := loadDevices(filepath.Join(h.s.stateDir, "pairing.json"))
	if err != nil || len(ds) != 2 || ds[0].APNsToken != "abcd" || ds[1].APNsToken != "cafe" {
		t.Fatalf("saved devices: %v", err)
	}
	// Both still authenticate after the update.
	h.pendingAs(a)
	h.pendingAs(b)
}

func TestRepairReplaces(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "16 Pro", "login", "git")
	b := newSigner(t, "desk", "yk-git")
	h.mustPair(a)
	h.mustPair(b)

	// Requests pending on both devices.
	chA := asyncSign(h.client(), a.pub("login"), []byte("a"))
	rA := h.waitPendingAs(a)
	chB := asyncSign(h.client(), b.pub("yk-git"), []byte("b"))
	rB := h.waitPendingAs(b)

	// The phone pairs again with a new transport key and a new login key. It keeps its git key.
	a2 := newSigner(t, "16 Pro", "login", "git", "ssh-ca")
	a2.keys["git"] = a.keys["git"]
	h.mustPair(a2)
	if waitResult(t, chA).err == nil {
		t.Fatal("the old phone's request survived the new pairing")
	}
	h.s.mu.Lock()
	if st, res := h.s.reqs[rA.ID].State, h.s.reqs[rA.ID].Result; st != StateFailed || res == nil || *res != "pairing changed" {
		t.Fatalf("old request: %s", st)
	}
	if h.s.reqs[rB.ID].State != StatePending {
		t.Fatal("the desk's request was failed")
	}
	h.s.mu.Unlock()
	want := []string{"16-Pro-git", "16-Pro-login", "16-Pro-ssh-ca", "desk-yk-git"}
	if got := listNames(t, h); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("list: %v", got)
	}
	keys, _ := h.client().List()
	if !bytes.Equal(keys[1].Blob, a2.pub("login").Marshal()) {
		t.Fatal("the old login key is still listed")
	}
	// The old transport key no longer works. The desk still does.
	if st, _ := h.doAs(a, "GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("old transport key: %d", st)
	}
	h.answerAs(b, rB.ID, true, sigBlob(t, b.keys["yk-git"], []byte("b")))
	if res := waitResult(t, chB); res.err != nil {
		t.Fatalf("desk sign after the phone re-paired: %v", res.err)
	}

	// The same transport key under a new name also replaces.
	a3 := newSigner(t, "iPhone", "login")
	a3.transport = a2.transport
	h.mustPair(a3)
	if n := len(h.s.Devices()); n != 2 {
		t.Fatalf("devices after a rename: %d", n)
	}
}

func TestPairConflicts(t *testing.T) {
	h := newHarness(t, nil)
	a := newSigner(t, "16 Pro", "login", "git")
	b := newSigner(t, "desk", "yk-git")
	h.mustPair(a)
	h.mustPair(b)
	before, _ := os.ReadFile(filepath.Join(h.s.stateDir, "pairing.json"))

	// A key name held by another device.
	c := newSigner(t, "laptop", "login")
	if st, body := h.pairSigner(c); st != 409 || !strings.Contains(string(body), "error") {
		t.Fatalf("name collision: %d %s", st, body)
	}
	// A blob in common replaces that device. If the new device also takes a
	// name from a device it does not replace, the whole pairing is refused.
	d := newSigner(t, "laptop", "yk-git")
	d.keys["mine"] = a.keys["git"]
	if st, body := h.pairSigner(d); st != 409 {
		t.Fatalf("blob shared with one device, name with another: %d %s", st, body)
	}
	after, _ := os.ReadFile(filepath.Join(h.s.stateDir, "pairing.json"))
	if !bytes.Equal(before, after) || len(h.s.Devices()) != 2 {
		t.Fatal("a refused pairing changed the devices")
	}
	// A refusal leaves the code usable.
	key, code := h.newLink()
	h.relayPub = key
	if st, _ := h.raw("POST", "/v1/pair", c.body(code), nil); st != 409 {
		t.Fatal("collision not refused")
	}
	e := newSigner(t, "laptop", "laptop-git")
	if st, b := h.raw("POST", "/v1/pair", e.body(code), nil); st != 200 {
		t.Fatalf("code after a 409: %d %s", st, b)
	}

	// A blob held by another device is never kept twice: the pairing replaces
	// that device (here the desk, under a new name).
	f := newSigner(t, "desk2", "yk-git2")
	f.keys["yk-git2"] = b.keys["yk-git"]
	h.mustPair(f)
	names := []string{}
	for _, di := range h.s.Devices() {
		names = append(names, di.Device)
	}
	sort.Strings(names)
	if strings.Join(names, ",") != "16 Pro,desk2,laptop" {
		t.Fatalf("devices: %v", names)
	}

	// A fourth device fits. A fifth is refused.
	fourth := newSigner(t, "fourth", "k4")
	h.mustPair(fourth)
	if st, body := h.pairSigner(newSigner(t, "fifth", "k5")); st != 409 {
		t.Fatalf("fifth device: %d %s", st, body)
	}
	// Re-pairing one of the four still works.
	again := newSigner(t, "fourth", "k4b")
	again.transport = fourth.transport
	h.mustPair(again)
	if n := len(h.s.Devices()); n != 4 {
		t.Fatalf("devices: %d", n)
	}
}

func TestLoadRefusesSharedKeys(t *testing.T) {
	dir := t.TempDir()
	a := newSigner(t, "a", "login")
	b := newSigner(t, "b", "git")
	b.keys["git"] = a.keys["login"]
	var ds []json.RawMessage
	for _, d := range []*signer{a, b} {
		var m map[string]any
		json.Unmarshal(d.body(""), &m)
		delete(m, "code")
		raw, _ := json.Marshal(m)
		ds = append(ds, raw)
	}
	file, _ := json.Marshal(map[string]any{"devices": ds})
	path := filepath.Join(dir, "pairing.json")
	os.WriteFile(path, file, 0o600)
	if _, err := loadDevices(path); err == nil {
		t.Fatal("two devices with one key blob loaded")
	}
}

func TestMigrateOldPairing(t *testing.T) {
	dir := t.TempDir()
	login, git, transport := p256(t), p256(t), p256(t)
	loginPub, _ := ssh.NewPublicKey(&login.PublicKey)
	gitPub, _ := ssh.NewPublicKey(&git.PublicKey)
	// The one-device format that the live relays hold.
	old, _ := json.MarshalIndent(map[string]any{
		"device":        "16 Pro",
		"apns_token":    "abcd",
		"apns_env":      "development",
		"transport_key": x963(&transport.PublicKey),
		"keys": map[string]string{
			"login": authorizedLine(loginPub, "iphone-agent-sign-login"),
			"git":   authorizedLine(gitPub, "iphone-agent-sign-git"),
		},
		"paired": 1797465600,
	}, "", "  ")
	path := filepath.Join(dir, "pairing.json")
	if _, err := LoadOrCreateKey(filepath.Join(dir, "relay.key")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, old, 0o600); err != nil {
		t.Fatal(err)
	}
	h := newHarnessDir(t, nil, dir)
	h.transport, h.login, h.git, h.loginPub, h.gitPub = transport, login, git, loginPub, gitPub
	h.relayPub = h.s.PublicKey()

	infos := h.s.Devices()
	if len(infos) != 1 || infos[0].Device != "16 Pro" || strings.Join(infos[0].Keys, ",") != "git,login" || infos[0].Paired != 1797465600 {
		t.Fatalf("migrated: %+v", infos)
	}
	data := []byte("after migration")
	ch := asyncSign(h.client(), loginPub, data)
	r := h.waitPending(1)[0]
	if r.Device != "16 Pro" || r.Key != "login" {
		t.Fatalf("request: %+v", r)
	}
	h.answer(r.ID, true, sigBlob(t, login, data))
	if res := waitResult(t, ch); res.err != nil || loginPub.Verify(data, res.sig) != nil {
		t.Fatalf("sign after migration: %v", res.err)
	}
	// The first start writes the new format, because it adds the relay's name.
	if ds, err := loadDevices(path); err != nil || len(ds) != 1 || ds[0].Relay != "test-relay" || ds[0].APNsToken != "abcd" || len(ds[0].Keys) != 2 || ds[0].Paired != 1797465600 {
		t.Fatalf("saved at the first start: %+v %v", ds, err)
	}
	if st, _ := h.do("POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"development"}`)); st != 200 {
		t.Fatal("token update refused")
	}
	b, _ := os.ReadFile(path)
	var f struct{ Devices []map[string]any }
	if err := json.Unmarshal(b, &f); err != nil || len(f.Devices) != 1 || f.Devices[0]["apns_token"] != "beef" {
		t.Fatalf("saved format: %s", b)
	}
	if fi, _ := os.Stat(path); fi.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", fi.Mode())
	}
}

func controlCall(t *testing.T, sock, cmd string) ControlReply {
	t.Helper()
	c, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.Write([]byte(cmd + "\n"))
	line, _ := bufio.NewReader(c).ReadBytes('\n')
	var r ControlReply
	if err := json.Unmarshal(line, &r); err != nil {
		t.Fatalf("%s: %q", cmd, line)
	}
	return r
}

func TestControlDevices(t *testing.T) {
	h := newHarness(t, nil)
	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go h.s.ServeControl(l)

	// No devices: an empty list, not a missing one.
	if r := controlCall(t, ctl, "devices"); !r.OK || r.Devices == nil || len(*r.Devices) != 0 {
		t.Fatalf("devices when unpaired: %+v", r)
	}
	if r := controlCall(t, ctl, "status"); !r.OK || r.Pending == nil || *r.Pending != 0 {
		t.Fatalf("status when idle: %+v", r)
	}
	a := newSigner(t, "16 Pro", "login", "git")
	b := newSigner(t, "desk", "yk-git", "yk-login")
	b.token = ""
	h.mustPair(a)
	h.mustPair(b)

	r := controlCall(t, ctl, "devices")
	if !r.OK || r.Devices == nil || len(*r.Devices) != 2 {
		t.Fatalf("devices: %+v", r)
	}
	da, db := (*r.Devices)[0], (*r.Devices)[1]
	raw, _ := base64.StdEncoding.DecodeString(x963(&a.transport.PublicKey))
	sum := sha256.Sum256(raw)
	if da.Device != "16 Pro" || da.TransportFP != "SHA256:"+base64.RawStdEncoding.EncodeToString(sum[:]) ||
		strings.Join(da.Keys, ",") != "git,login" || !da.Push || da.Paired == 0 {
		t.Fatalf("phone: %+v", da)
	}
	if db.Device != "desk" || strings.Join(db.Keys, ",") != "yk-git,yk-login" || db.Push {
		t.Fatalf("desk: %+v", db)
	}

	// unpair <device> removes that one and fails its pending requests.
	chA := asyncSign(h.client(), a.pub("login"), []byte("a"))
	rA := h.waitPendingAs(a)
	chB := asyncSign(h.client(), b.pub("yk-login"), []byte("b"))
	rB := h.waitPendingAs(b)
	if rep := controlCall(t, ctl, "status"); !rep.OK || rep.Pending == nil || *rep.Pending != 2 {
		t.Fatalf("status with 2 pending: %+v", rep)
	}
	if rep := controlCall(t, ctl, "unpair nobody"); rep.OK {
		t.Fatal("unpair of an unknown device succeeded")
	}
	if rep := controlCall(t, ctl, "unpair desk"); !rep.OK {
		t.Fatalf("unpair desk: %+v", rep)
	}
	if waitResult(t, chB).err == nil {
		t.Fatal("the desk's request survived its unpair")
	}
	h.s.mu.Lock()
	if res := h.s.reqs[rB.ID].Result; h.s.reqs[rB.ID].State != StateFailed || res == nil || *res != "unpaired" {
		t.Fatal("desk request not failed with unpaired")
	}
	if h.s.reqs[rA.ID].State != StatePending {
		t.Fatal("the phone's request was failed")
	}
	h.s.mu.Unlock()
	if got := listNames(t, h); strings.Join(got, ",") != "16-Pro-git,16-Pro-login" {
		t.Fatalf("list: %v", got)
	}
	if st, _ := h.doAs(b, "GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("unpaired desk: %d", st)
	}
	h.answerAs(a, rA.ID, false, "")
	waitResult(t, chA)

	// A name with a space works. The last device gone removes the file.
	if rep := controlCall(t, ctl, "unpair 16 Pro"); !rep.OK {
		t.Fatalf("unpair 16 Pro: %+v", rep)
	}
	if got := listNames(t, h); len(got) != 0 {
		t.Fatalf("list: %v", got)
	}
	if _, err := os.Stat(filepath.Join(h.s.stateDir, "pairing.json")); !os.IsNotExist(err) {
		t.Fatal("pairing.json still there")
	}
}

// The signed answer to a pairing names the body that the relay took. So a device notices when a
// proxy changed one key, and when a proxy answers with an older, signed answer.
func TestPairAnswerNamesTheBody(t *testing.T) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "login", "ssh-ca")
	pair := func(change func(body []byte) []byte) (sent []byte, answer string) {
		t.Helper()
		key, code := h.newLink()
		h.relayPub = key // raw checks the signature of the answer
		sent = phone.body(code)
		st, b := h.raw("POST", "/v1/pair", change(sent), nil)
		var r struct {
			Relay, RK string
			Body      string `json:"body_sha256"`
		}
		if err := json.Unmarshal(b, &r); st != 200 || err != nil || r.RK != h.s.RK() || r.Relay != "test-relay" {
			t.Fatalf("pair: %d %s", st, b)
		}
		return sent, r.Body
	}
	hexSum := func(b []byte) string { sum := sha256.Sum256(b); return hex.EncodeToString(sum[:]) }

	sent, first := pair(func(b []byte) []byte { return b })
	if first != hexSum(sent) {
		t.Fatalf("answer %q for the body %s", first, sent)
	}
	// The same device and the same keys, with a new code: the older answer does not fit.
	sent, second := pair(func(b []byte) []byte { return b })
	if second != hexSum(sent) || second == first {
		t.Fatalf("second answer %q, first %q", second, first)
	}
	other := newSigner(t, "iphone", "ssh-ca")
	sent, got := pair(func(b []byte) []byte {
		return bytes.Replace(b, []byte(authorizedLine(phone.pub("ssh-ca"), "")), []byte(authorizedLine(other.pub("ssh-ca"), "")), 1)
	})
	if got == "" || got == hexSum(sent) {
		t.Fatalf("a changed key gives the answer %q", got)
	}
}
