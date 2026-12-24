package server

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// stuckWriter is a client that never reads: Write blocks until release closes.
type stuckWriter struct {
	header  http.Header
	writing chan struct{}
	release chan struct{}
}

func newStuckWriter() *stuckWriter {
	return &stuckWriter{header: http.Header{}, writing: make(chan struct{}), release: make(chan struct{})}
}

func (w *stuckWriter) Header() http.Header { return w.header }
func (w *stuckWriter) WriteHeader(int)     {}
func (w *stuckWriter) Write(b []byte) (int, error) {
	close(w.writing)
	<-w.release
	return len(b), nil
}

// A client that does not read its answer must not hold up the relay.
func TestSlowReaderHoldsNoLock(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	data := []byte("d")
	ch := asyncSign(h.client(), h.loginPub, data)
	id := h.waitPending(1)[0].ID
	approve, _ := json.Marshal(map[string]any{"approve": true, "signature": sigBlob(t, h.login, data)})
	keys, _ := json.Marshal(map[string]any{"keys": map[string]string{"login": authorizedLine(h.loginPub, "l")}})
	for _, c := range []struct {
		method, path string
		body         []byte
	}{
		{"POST", "/v1/requests/" + id + "/answer", approve},
		{"POST", "/v1/requests/" + id + "/answer", approve}, // now a 409
		{"POST", "/v1/requests/" + newID() + "/answer", approve},
		{"POST", "/v1/token", []byte(`{"apns_token":"aa","apns_env":"production"}`)},
		{"POST", "/v1/keys", keys},
		{"POST", "/v1/pair", h.pairBody("AAAAAAAAAAAAAAAAAAAAAA")},
		{"GET", "/v1/requests", nil},
		{"DELETE", "/v1/device", nil},
	} {
		r := httptest.NewRequest(c.method, c.path, bytes.NewReader(c.body))
		r.Header = h.headers(c.method, c.path, c.body, authOpts{})
		w := newStuckWriter()
		done := make(chan struct{})
		go func() { h.s.Handler().ServeHTTP(w, r); close(done) }()
		<-w.writing
		if !h.s.mu.TryLock() {
			// Another goroutine can hold it for a moment.
			time.Sleep(200 * time.Millisecond)
			if !h.s.mu.TryLock() {
				t.Fatalf("%s %s: the lock is held during the write", c.method, c.path)
			}
		}
		h.s.mu.Unlock()
		close(w.release)
		<-done
	}
	if res := waitResult(t, ch); res.err != nil {
		t.Fatal(res.err)
	}
}

// The timer of a request stops while the machine sleeps. The wall clock decides.
func TestAnswerAfterExpires(t *testing.T) {
	h, phone, _ := pickSetup(t)
	data := sshsigData([]byte("p"))
	start := time.Now()
	ch := h.asyncSignAny("yk-git,git", data)
	r := h.waitPendingAs(phone)
	// One second before the end, the request is still open.
	h.s.Now = func() time.Time { return time.Unix(r.Expires-1, 0) }
	if h.s.PendingCount() != 2 {
		t.Fatal("ended too early")
	}
	h.s.Now = func() time.Time { return time.Unix(r.Expires, 0) }
	m, _ := json.Marshal(map[string]any{"approve": true, "signature": sigBlob(t, phone.keys["git"], data)})
	path := "/v1/requests/" + r.ID + "/answer"
	st, b := h.raw("POST", path, m, h.headers("POST", path, m, authOpts{key: phone.transport, time: r.Expires}))
	var got Request
	json.Unmarshal(b, &got)
	if st != 409 || got.State != StateExpired || got.Result == nil {
		t.Fatalf("late answer: %d %s", st, b)
	}
	if h.s.PendingCount() != 0 {
		t.Fatal("the other request of the group is still pending")
	}
	if b := waitReply(t, ch); len(b) != 1 || b[0] != agentExtensionFailure {
		t.Fatalf("client got %x", b)
	}
	if time.Since(start) > 4*time.Second {
		t.Fatal("the client waited for the timer")
	}
}

// The sweep ends such a request, so the client does not wait for a stopped timer.
func TestSweepEndsExpired(t *testing.T) {
	h, phone, _ := pickSetup(t)
	ch := asyncSign(h.client(), phone.pub("login"), []byte("x"))
	r := h.waitPendingAs(phone)
	h.s.Now = func() time.Time { return time.Unix(r.Expires, 0) }
	start := time.Now()
	h.s.Sweep()
	if waitResult(t, ch).err == nil || time.Since(start) > 2*time.Second {
		t.Fatal("the request did not end")
	}
}

// answer itself checks the time, also when no sweep ran before it.
func TestAnswerChecksExpires(t *testing.T) {
	h, phone, _ := pickSetup(t)
	ch := asyncSign(h.client(), phone.pub("login"), []byte("x"))
	r := h.waitPendingAs(phone)
	h.s.Now = func() time.Time { return time.Unix(r.Expires, 0) }
	blob, _ := base64.StdEncoding.DecodeString(sigBlob(t, phone.keys["login"], []byte("x")))
	h.s.mu.Lock()
	dev := h.s.devices[0]
	h.s.mu.Unlock()
	if st, _ := h.s.answer(dev, r.ID, true, blob); st != 409 {
		t.Fatalf("late answer: %d", st)
	}
	waitResult(t, ch)
}

// A certificate from a slow or a skewed device, and the texts for the two refusals that the
// owner can fix.
func TestCertClockAndRename(t *testing.T) {
	h, ca, _ := certHarness(t)
	eph := ed25519Pub(t)
	ch := rawCert(t, h.sock, "ssh-ca", eph.Marshal())
	r := h.waitPending(1)[0]
	send := func(o certOpts) (int, string) {
		o.key, o.signer = eph, ca
		st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(makeCert(t, r.ID, o)))
		return st, string(b)
	}
	if st, b := send(certOpts{after: time.Now().Add(30 * time.Second)}); st != 400 || !strings.Contains(b, "clock of this device is ahead") {
		t.Fatalf("early: %d %s", st, b)
	}
	if st, b := send(certOpts{after: time.Now().Add(-11 * time.Minute)}); st != 400 || b != `{"error":"bad certificate"}` {
		t.Fatalf("old: %d %s", st, b)
	}
	if !strings.Contains(h.logs.String(), "answer refused: id="+r.ID) || !strings.Contains(h.logs.String(), "certificate start is not now") {
		t.Fatalf("no reason in the log:\n%s", h.logs.String())
	}
	if st, b := send(certOpts{after: time.Now().Add(-9 * time.Minute)}); st != 200 {
		t.Fatalf("a slow touch: %d %s", st, b)
	}
	if _, err := ssh.ParsePublicKey(waitBytes(t, ch)[9:]); err != nil {
		t.Fatal(err)
	}

	// The owner renames the relay. The device still builds certificates for the old name.
	h2 := newHarnessDir(t, func(c *Config) { c.Name = "new-name" }, h.s.stateDir)
	h2.transport, h2.relayPub = h.transport, h.relayPub
	if !strings.Contains(h2.logs.String(), `the relay was "test-relay" when device "16 Pro" paired and is now "new-name"`) {
		t.Fatalf("no warning at start:\n%s", h2.logs.String())
	}
	if ps := h2.s.Problems(); len(ps) != 1 || !strings.Contains(ps[0], "new-name") {
		t.Fatalf("problems: %q", ps)
	}
	ch = rawCert(t, h2.sock, "ssh-ca", eph.Marshal())
	r = h2.waitPending(1)[0]
	st, b := h2.answer(r.ID, true, base64.StdEncoding.EncodeToString(makeCert(t, r.ID, certOpts{key: eph, signer: ca})))
	if st != 400 || !strings.Contains(string(b), "renamed from test-relay to new-name. Pair this device again") {
		t.Fatalf("renamed: %d %s", st, b)
	}
	h2.answer(r.ID, false, "")
	waitBytes(t, ch)
}
