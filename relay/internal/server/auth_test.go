package server

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// saved returns the stored devices by name.
func saved(t *testing.T, h *harness) map[string]*Device {
	t.Helper()
	ds, err := loadDevices(h.s.pairingPath())
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]*Device{}
	for _, d := range ds {
		out[d.Device] = d
	}
	return out
}

// TestAuthText pins the signed text, as docs/design.md writes it.
func TestAuthText(t *testing.T) {
	s := &Server{rk: "0123456789abcdef"}
	want := "agent-sign-phone-v1\n0123456789abcdef\nGET\n/v1/requests\n1797465600\nbm9uY2U\n1.4.0+dev\n" +
		"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	if got := string(s.phoneMessage("GET", "/v1/requests", "1797465600", "bm9uY2U", "1.4.0+dev", nil)); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

// A call that one relay gets does not work at another relay with the same device.
func TestAuthOtherRelay(t *testing.T) {
	a, b := newHarness(t, nil), newHarness(t, nil)
	phone := newSigner(t, "iphone", "git")
	a.mustPair(phone)
	b.mustPair(phone)
	hd := a.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport})
	if st, _ := b.raw("GET", "/v1/requests", nil, hd); st != 401 {
		t.Fatalf("another relay: %d", st)
	}
	if st, _ := a.raw("GET", "/v1/requests", nil, hd); st != 200 {
		t.Fatalf("its own relay: %d", st)
	}
}

// Each header is needed, and the signature covers the version.
func TestAuthHeaders(t *testing.T) {
	h, phone, _ := pairTwo(t)
	path := "/v1/requests"
	for _, name := range []string{"Agent-Sign-Time", "Agent-Sign-Nonce", "Agent-Sign-Version", "Agent-Sign-Auth"} {
		hd := h.headers("GET", path, nil, authOpts{key: phone.transport})
		hd.Del(name)
		if st, _ := h.raw("GET", path, nil, hd); st != 401 {
			t.Errorf("without %s: %d", name, st)
		}
	}
	hd := h.headers("GET", path, nil, authOpts{key: phone.transport})
	hd.Set("Agent-Sign-Version", "9.0.0+dev")
	if st, _ := h.raw("GET", path, nil, hd); st != 401 {
		t.Errorf("a changed version: %d", st)
	}
	commit := strings.Repeat("0a", 20)
	for version, want := range map[string]int{
		"1.4.0+" + commit: 200, "1.4.0-rc.1+x+dev": 200, strings.Repeat("1", 39) + "+" + commit: 200,
		strings.Repeat("1", 40) + "+" + commit: 401, // 81 characters
		"1.4.0":                                401, "+dev": 401, "1.4.0+": 401, "1.4.0+abc": 401, "1.4.0+" + strings.ToUpper(commit): 401,
		"1 4+dev": 401, "1_4+dev": 401, "\u00e9+dev": 401,
	} {
		if st, _ := h.raw("GET", path, nil, h.headers("GET", path, nil, authOpts{key: phone.transport, version: version})); st != want {
			t.Errorf("version %q: %d, want %d", version, st, want)
		}
	}
}

// The relay keeps the version of each device. It writes the file only for a new version.
func TestDeviceVersion(t *testing.T) {
	h, phone, desk := pairTwo(t)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	call := func(version string, at time.Time, want int) {
		t.Helper()
		hd := h.headers("GET", "/v1/requests", nil, authOpts{key: desk.transport, version: version, time: at.Unix()})
		if st, b := h.raw("GET", "/v1/requests", nil, hd); st != want {
			t.Fatalf("%s: %d %s", version, st, b)
		}
	}
	check := func(h *harness, version string, seen, inFile time.Time) {
		t.Helper()
		if i := h.s.Devices()[1]; i.Version != version || i.Seen != seen.Unix() {
			t.Fatalf("got %q at %d, want %q at %d", i.Version, i.Seen, version, seen.Unix())
		}
		if d := saved(t, h)["desk"]; d.Version != version || d.Seen != inFile.Unix() {
			t.Fatalf("file: %q at %d, want %q at %d", d.Version, d.Seen, version, inFile.Unix())
		}
	}
	if i := h.s.Devices()[1]; i.Version != "" || i.Seen != 0 {
		t.Fatalf("before the first call: %+v", i)
	}
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
		t.Fatal("report")
	}
	call("1.1.0+dev", now, 200)
	check(h, "1.1.0+dev", base, base)
	// The new version changes the entry. The presence report stays.
	if !h.active("yk-git") {
		t.Fatal("the presence report is gone")
	}
	before, _ := os.Stat(h.s.pairingPath())
	now = base.Add(time.Minute)
	call("1.1.0+dev", now, 200)
	check(h, "1.1.0+dev", now, base)
	if after, _ := os.Stat(h.s.pairingPath()); !os.SameFile(before, after) {
		t.Fatal("a second call with the same version wrote pairing.json")
	}
	// A refused call counts for nothing.
	call("6.6.6+dev", now.Add(-5*time.Minute), 401)
	check(h, "1.1.0+dev", now, base)
	now = base.Add(2 * time.Minute)
	call("1.2.0+dev", now, 200)
	check(h, "1.2.0+dev", now, now)
	if saved(t, h)["iphone"].Version != "" {
		t.Fatal("the other device has a version")
	}
	// A keys change and a restart keep both. A new pairing starts again.
	if st, _ := h.raw("POST", "/v1/keys", desk.keysBody(), h.headers("POST", "/v1/keys", desk.keysBody(),
		authOpts{key: desk.transport, version: "1.2.0+dev", time: now.Unix()})); st != 200 {
		t.Fatal("keys")
	}
	last := now
	now = base.Add(30 * 24 * time.Hour)
	call("1.2.0+dev", now, 200)
	check(h, "1.2.0+dev", now, last)
	if h.s.Devices()[1].SeenSaved {
		t.Fatal("a call since the start counts as a saved one")
	}
	// The file has the time of the version change, not of the last call. The relay says so
	// until the device calls again.
	h2 := newHarnessDir(t, nil, h.s.stateDir)
	h2.s.started = now.Add(time.Minute)
	check(h2, "1.2.0+dev", last, last)
	if !h2.s.Devices()[1].SeenSaved {
		t.Fatal("the time from the file counts as the last call")
	}
	h2.s.Now = func() time.Time { return now.Add(2 * time.Minute) }
	hd := h2.headers("GET", "/v1/requests", nil, authOpts{key: desk.transport, version: "1.2.0+dev", time: now.Unix() + 120})
	if st, b := h2.raw("GET", "/v1/requests", nil, hd); st != 200 {
		t.Fatalf("after the restart: %d %s", st, b)
	}
	check(h2, "1.2.0+dev", now.Add(2*time.Minute), last)
	if h2.s.Devices()[1].SeenSaved {
		t.Fatal("still a saved time after a call")
	}
	h.mustPair(desk)
	if i := h.s.Devices()[1]; i.Device != "desk" || i.Version != "" || i.Seen != 0 {
		t.Fatalf("after a new pairing: %+v", i)
	}
	h.s.Now = time.Now
	h.pendingAs(phone)
}

// A version that the disk refuses does not refuse the call. The sweeper saves it later.
func TestVersionWhenTheSaveFails(t *testing.T) {
	h, _, desk := pairTwo(t)
	fix := breakSaves(t, h)
	h.pendingAs(desk)
	fix()
	h.s.retrySave()
	if v := saved(t, h)["desk"].Version; v != "1.0.0+dev" {
		t.Fatalf("saved version %q", v)
	}
}

func TestClockRefusal(t *testing.T) {
	h, phone, _ := pairTwo(t)
	st, b := h.raw("GET", "/v1/requests", nil, h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport, time: time.Now().Unix() - 130}))
	var e errorBody
	json.Unmarshal(b, &e)
	if st != 401 || !strings.Contains(e.Error, "clock") || e.Time < time.Now().Unix()-5 {
		t.Fatalf("clock: %d %s", st, b)
	}
	// Only a paired device learns the cause.
	st, b = h.raw("GET", "/v1/requests", nil, h.headers("GET", "/v1/requests", nil, authOpts{key: p256(t), time: time.Now().Unix() - 130}))
	if st != 401 || string(b) != `{"error":"unauthorized","protocol":1}` {
		t.Fatalf("stranger: %d %s", st, b)
	}
}

// A nonce works once, for as long as its time is accepted.
func TestNonceKeepTime(t *testing.T) {
	h, phone, _ := pairTwo(t)
	base := time.Now()
	hd := h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport, time: base.Unix()})
	if st, _ := h.raw("GET", "/v1/requests", nil, hd); st != 200 {
		t.Fatalf("first use: %d", st)
	}
	for _, after := range []time.Duration{time.Second, time.Minute, 119 * time.Second} {
		h.s.Now = func() time.Time { return base.Add(after) }
		if st, _ := h.raw("GET", "/v1/requests", nil, hd); st != 401 {
			t.Fatalf("again after %v: %d", after, st)
		}
	}
	// The sweep frees the nonce when its keep time is over, and not earlier.
	count := func() int {
		h.s.mu.Lock()
		defer h.s.mu.Unlock()
		return len(h.s.nonces)
	}
	h.s.Now = func() time.Time { return base.Add(nonceKeep - time.Second) }
	h.s.Sweep()
	if count() == 0 {
		t.Fatal("the sweep dropped a nonce too early")
	}
	h.s.Now = func() time.Time { return base.Add(nonceKeep + time.Minute) }
	h.s.Sweep()
	if count() != 0 {
		t.Fatal("the sweep kept old nonces")
	}
}

// A call that changed the keys or the token does not work again after a restart.
func TestReplayAfterRestart(t *testing.T) {
	h := newHarness(t, nil)
	d := newSigner(t, "iphone", "login", "git")
	h.mustPair(d)
	body := d.keysBody()
	hd := h.headers("POST", "/v1/keys", body, authOpts{key: d.transport})
	if st, _ := h.raw("POST", "/v1/keys", body, hd); st != 200 {
		t.Fatal("keys")
	}
	token := []byte(`{"apns_token":"aa","apns_env":"production"}`)
	thd := h.headers("POST", "/v1/token", token, authOpts{key: d.transport})
	if st, _ := h.raw("POST", "/v1/token", token, thd); st != 200 {
		t.Fatal("token")
	}
	delete(d.keys, "login")
	if st, _ := h.updateKeys(d); st != 200 {
		t.Fatal("delete")
	}
	h2 := newHarnessDir(t, nil, h.s.stateDir)
	if st, _ := h2.raw("POST", "/v1/keys", body, hd); st != 401 {
		t.Fatalf("keys call after a restart: %d", st)
	}
	if st, _ := h2.raw("POST", "/v1/token", token, thd); st != 401 {
		t.Fatalf("token call after a restart: %d", st)
	}
	if got := listNames(t, h2); strings.Join(got, ",") != "iphone-git" {
		t.Fatalf("list: %v", got)
	}
	// The same after a new pairing with the same transport key and another restart.
	h2.mustPair(d)
	h3 := newHarnessDir(t, nil, h.s.stateDir)
	if st, _ := h3.raw("POST", "/v1/keys", body, hd); st != 401 {
		t.Fatalf("keys call after a new pairing: %d", st)
	}
}

func TestCallsAreBounded(t *testing.T) {
	var d Device
	now := time.Unix(1_800_000_000, 0)
	for i := 0; i < maxCalls+5; i++ {
		d.addCall([16]byte{byte(i)}, now.Unix(), now)
	}
	if len(d.Calls) != maxCalls || !strings.HasPrefix(d.Calls[0].Nonce, "BQ") { // nonce 5
		t.Fatalf("%d calls, first %q", len(d.Calls), d.Calls[0].Nonce)
	}
	d.addCall([16]byte{99}, now.Unix()+700, now.Add(700*time.Second))
	if len(d.Calls) != 1 {
		t.Fatalf("%d calls after the keep time", len(d.Calls))
	}
}

// The relay signs no path that a caller made up.
func TestUnknownPathIsNotSigned(t *testing.T) {
	for _, allow := range [][]string{nil, {"10.0.0.2"}} {
		h := newHarness(t, func(c *Config) { c.AllowFrom = allow })
		for _, path := range []string{
			"/v1/nothing", "/", "/v1/requests/", "/v1/requests/short", "/v1/requests%0A%7B%22requests%22:[]%7D",
			"/v1/requests/" + newID() + "/other", "/v1/requests/" + newID() + "%0Ax", "/v1/requests/" + newID() + "%0A", "/v1/requests/%0D" + newID() + "/answer", "/v1/requests/" + newID() + "/answer/answer",
		} {
			resp, err := http.Get(h.hs.URL + path)
			if err != nil {
				t.Fatal(err)
			}
			b, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode != 404 || resp.Header.Get("Agent-Sign-Signature") != "" || string(b) != `{"error":"not found"}` {
				t.Errorf("%s: %d %s, signature %q", path, resp.StatusCode, b, resp.Header.Get("Agent-Sign-Signature"))
			}
		}
	}
}

func TestAllowed(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.AllowFrom = []string{"10.0.0.2", "::1"} })
	for addr, want := range map[string]bool{
		"10.0.0.2:99": true, "[::ffff:10.0.0.2]:99": true, "[::1]:99": true,
		"10.0.0.3:99": false, "127.0.0.1:99": false, "10.0.0.2": false, "x:1": false,
	} {
		if h.s.allowed(addr) != want {
			t.Errorf("%s: want %v", addr, want)
		}
	}
	// A listed source gets through the handler.
	r := httptest.NewRequest("GET", "/v1/requests", nil)
	r.RemoteAddr = "10.0.0.2:99"
	w := httptest.NewRecorder()
	h.s.Handler().ServeHTTP(w, r)
	if w.Code != 401 {
		t.Fatalf("listed source: %d", w.Code)
	}
}

func TestBodyCap(t *testing.T) {
	h, phone, _ := pairTwo(t)
	if st, _ := h.doAs(phone, "POST", "/v1/token", bytes.Repeat([]byte("x"), 64<<10)); st != 400 {
		t.Fatalf("a body at the cap: %d", st)
	}
	if st, _ := h.doAs(phone, "POST", "/v1/token", bytes.Repeat([]byte("x"), 64<<10+1)); st != 413 {
		t.Fatalf("a body over the cap: %d", st)
	}
}

// Each refusal leaves a line with the reason, and a flood leaves one line a minute.
func TestRefusalsAreLogged(t *testing.T) {
	h, phone, _ := pairTwo(t)
	base := time.Now()
	h.raw("GET", "/v1/requests", nil, h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport, time: base.Unix() - 200}))
	bad := h.pairBody(base64.RawURLEncoding.EncodeToString(make([]byte, 16)))
	h.raw("POST", "/v1/pair", bad, nil)
	for i := 0; i < 5; i++ {
		h.raw("GET", "/v1/requests", nil, h.headers("GET", "/v1/requests", nil, authOpts{key: p256(t)}))
	}
	logs := h.logs.String()
	for _, want := range []string{refusedClock, "bad pairing code", refusedSig, "from=127.0.0.1:", `path="/v1/pair"`} {
		if !strings.Contains(logs, want) {
			t.Errorf("no %q in\n%s", want, logs)
		}
	}
	if n := strings.Count(logs, refusedSig); n != 1 {
		t.Fatalf("%d lines for one reason", n)
	}
	h.s.Now = func() time.Time { return base.Add(2 * time.Minute) }
	h.raw("GET", "/v1/requests", nil, h.headers("GET", "/v1/requests", nil, authOpts{key: p256(t)}))
	if !strings.Contains(h.logs.String(), "(4 more since the last line)") {
		t.Fatalf("no count of dropped lines:\n%s", h.logs.String())
	}
}

// The device may go between the signature check and the use of the call.
func TestUnpairDuringCall(t *testing.T) {
	h, _, _ := pairTwo(t)
	h.s.mu.Lock()
	dev := h.s.devices[1]
	h.s.mu.Unlock()
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatal(err)
	}
	h.s.mu.Lock()
	d, why := h.s.admitLocked(dev, phoneCall{time: time.Now().Unix()}, time.Now())
	h.s.mu.Unlock()
	if d != nil || why != refusedSig {
		t.Fatalf("a removed device was accepted: %v %q", d, why)
	}
	from := phoneCall{dev: dev, time: time.Now().Unix()}
	if st, _ := h.s.setToken(from, tokenBody{APNsToken: "aa", APNsEnv: "production"}); st != 401 {
		t.Fatalf("token: %d", st)
	}
	parsed := *dev
	if st, _ := h.s.setKeys(from, &parsed); st != 401 {
		t.Fatalf("keys: %d", st)
	}
}

// A token save while a keys call runs makes a new entry for the device. The keys call must
// still work, and must keep the new token.
func TestConcurrentCallsOfOneDevice(t *testing.T) {
	h, phone, _ := pairTwo(t)
	h.s.mu.Lock()
	dev := h.s.devices[0]
	h.s.mu.Unlock()
	if st, _ := h.doAs(phone, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatal("token")
	}
	w := httptest.NewRecorder()
	h.s.handleKeys(w, "/v1/keys", phoneCall{dev: dev, nonce: [16]byte{1}, time: time.Now().Unix()}, phone.keysBody())
	if w.Code != 200 {
		t.Fatalf("keys with the earlier entry: %d %s", w.Code, w.Body)
	}
	ds, err := loadDevices(h.s.pairingPath())
	if err != nil || ds[0].APNsToken != "beef" {
		t.Fatalf("the keys call wrote the old token back: %v", err)
	}
	h.s.mu.Lock()
	cur, why := h.s.admitLocked(dev, phoneCall{nonce: [16]byte{2}, time: time.Now().Unix()}, time.Now())
	ok := cur == h.s.devices[0]
	h.s.mu.Unlock()
	if why != "" || !ok {
		t.Fatalf("admit with the earlier entry: %q", why)
	}
}

func TestRemoveDevice(t *testing.T) {
	h, phone, desk := pairTwo(t)
	ch := asyncSign(h.client(), desk.pub("yk-login"), []byte("x"))
	r := h.waitPendingAs(desk)
	if st, _ := h.doAs(desk, "POST", "/v1/device", nil); st != 405 {
		t.Fatalf("POST: %d", st)
	}
	if st, _ := h.raw("DELETE", "/v1/device", nil, nil); st != 401 {
		t.Fatalf("unsigned: %d", st)
	}
	if st, _ := h.doAs(desk, "DELETE", "/v1/device", []byte("{}")); st != 400 {
		t.Fatalf("with a body: %d", st)
	}
	key, code := h.newLink()
	if st, b := h.doAs(desk, "DELETE", "/v1/device", nil); st != 200 || string(b) != `{"ok":true}` {
		t.Fatalf("remove: %d %s", st, b)
	}
	if waitResult(t, ch).err == nil {
		t.Fatal("the request survived")
	}
	h.s.mu.Lock()
	res := h.s.reqs[r.ID].Result
	h.s.mu.Unlock()
	if res == nil || *res != "unpaired" {
		t.Fatalf("result %v", res)
	}
	if st, _ := h.doAs(desk, "GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("after the removal: %d", st)
	}
	if got := listNames(t, h); strings.Join(got, ",") != "iphone-git,iphone-login" {
		t.Fatalf("list: %v", got)
	}
	h.pendingAs(phone)
	// The open pairing code still works, so the device can pair again.
	h.relayPub = key
	if st, b := h.raw("POST", "/v1/pair", desk.body(code), nil); st != 200 {
		t.Fatalf("pair again: %d %s", st, b)
	}
}

func TestPairNameTaken(t *testing.T) {
	h := newHarness(t, nil)
	first := newSigner(t, "mac-desk", "yk-git")
	h.mustPair(first)
	second := newSigner(t, "mac-desk", "mac-git")
	st, b := h.pairSigner(second)
	want := `{"error":"device name mac-desk is taken by another device. Unpair it first, or pair under another name."}`
	if st != 409 || string(b) != want {
		t.Fatalf("second device: %d %s", st, b)
	}
	h.pendingAs(first)
	// The same transport key, or one key in common, still replaces.
	same := newSigner(t, "mac-desk", "mac-git")
	same.transport = first.transport
	h.mustPair(same)
	reinstalled := newSigner(t, "mac-desk", "mac-git")
	reinstalled.keys["mac-git"] = same.keys["mac-git"]
	h.mustPair(reinstalled)
	if ds := h.s.Devices(); len(ds) != 1 {
		t.Fatalf("devices: %+v", ds)
	}
}

func TestPairCodeLimits(t *testing.T) {
	h := newHarness(t, nil)
	h.newLink()
	// The deadline must hold no monotonic time, which stops while the machine sleeps.
	if h.s.codeExp != h.s.codeExp.Round(0) {
		t.Fatal("the code deadline uses the monotonic clock")
	}
	d := newSigner(t, "iphone", "git")
	key, code := h.newLink()
	h.relayPub = key
	base := time.Now()
	h.s.Now = func() time.Time { return base.Add(9 * time.Minute) }
	if st, b := h.raw("POST", "/v1/pair", d.body(code), nil); st != 200 {
		t.Fatalf("after 9 minutes: %d %s", st, b)
	}
	if _, err := os.Stat(filepath.Join(h.s.stateDir, "pairing.json")); err != nil {
		t.Fatal(err)
	}
}

// The sweep drops finished requests after 10 minutes, and git payloads after 2.
func TestSweepFreesMemory(t *testing.T) {
	h, phone, _ := pairTwo(t)
	c := h.client()
	if _, err := c.Extension(extPayload, []byte{0, 0, 0, 1, 'p'}); err != nil {
		t.Fatal(err)
	}
	ch := asyncSign(c, phone.pub("login"), []byte("x"))
	h.answerAs(phone, h.waitPendingAs(phone).ID, false, "")
	waitResult(t, ch)
	base := time.Now()
	for _, s := range []struct {
		after          time.Duration
		reqs, payloads int
	}{
		{payloadKeep - 5*time.Second, 1, 1},
		{payloadKeep + time.Second, 1, 0},
		{finishedKeep - 5*time.Second, 1, 0},
		{finishedKeep + time.Second, 0, 0},
	} {
		h.s.Now = func() time.Time { return base.Add(s.after) }
		h.s.Sweep()
		h.s.mu.Lock()
		reqs, payloads := len(h.s.reqs), len(h.s.payloads)
		h.s.mu.Unlock()
		if reqs != s.reqs || payloads != s.payloads {
			t.Fatalf("after %v: %d requests, %d payload lists", s.after, reqs, payloads)
		}
	}
}
