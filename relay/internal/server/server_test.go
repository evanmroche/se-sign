package server

import (
	"bufio"
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"

	"github.com/evanmroche/agent-sign/relay/internal/caller"
	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

type syncBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuf) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

type harness struct {
	t         *testing.T
	s         *Server
	hs        *httptest.Server
	sock      string
	logs      *syncBuf
	relayPub  ed25519.PublicKey
	transport *ecdsa.PrivateKey
	login     *ecdsa.PrivateKey
	git       *ecdsa.PrivateKey
	loginPub  ssh.PublicKey
	gitPub    ssh.PublicKey
}

func p256(t *testing.T) *ecdsa.PrivateKey {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

// shortDir returns a directory with a short path, because macOS limits Unix
// socket paths to 104 bytes.
func shortDir(t *testing.T) string {
	d, err := os.MkdirTemp("/tmp", "ses")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(d) })
	return d
}

func newHarness(t *testing.T, mod func(*Config)) *harness {
	t.Helper()
	return newHarnessDir(t, mod, t.TempDir())
}

// newHarnessDir starts a relay on an existing state directory.
func newHarnessDir(t *testing.T, mod func(*Config), stateDir string) *harness {
	t.Helper()
	cfg := Config{Name: "test-relay", URL: "https://signer.test", Listen: "127.0.0.1:0", TimeoutSeconds: 5}
	if mod != nil {
		mod(&cfg)
	}
	logs := &syncBuf{}
	s, err := New(cfg, stateDir, log.New(logs, "", 0))
	if err != nil {
		t.Fatal(err)
	}
	sock := filepath.Join(shortDir(t), "agent.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go s.ServeAgent(l)
	hs := httptest.NewServer(s.Handler())
	t.Cleanup(hs.Close)
	h := &harness{t: t, s: s, hs: hs, sock: sock, logs: logs,
		transport: p256(t), login: p256(t), git: p256(t)}
	h.loginPub, _ = ssh.NewPublicKey(&h.login.PublicKey)
	h.gitPub, _ = ssh.NewPublicKey(&h.git.PublicKey)
	return h
}

func authorizedLine(pub ssh.PublicKey, comment string) string {
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))) + " " + comment
}

func x963(k *ecdsa.PublicKey) string {
	b, err := k.Bytes()
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(b)
}

func (h *harness) pairBody(code string) []byte {
	return h.pairBodyKeys(code, map[string]string{
		"login": authorizedLine(h.loginPub, "iphone-agent-sign-login"),
		"git":   authorizedLine(h.gitPub, "iphone-agent-sign-git"),
	})
}

func (h *harness) pairBodyKeys(code string, keys map[string]string) []byte {
	b, _ := json.Marshal(map[string]any{
		"code":          code,
		"device":        "16 Pro",
		"apns_token":    "abcd",
		"apns_env":      "development",
		"transport_key": x963(&h.transport.PublicKey),
		"keys":          keys,
	})
	return b
}

// newLink asks for a pairing link and returns its key and code.
func (h *harness) newLink() (ed25519.PublicKey, string) {
	link, err := h.s.NewPairLink()
	if err != nil {
		h.t.Fatal(err)
	}
	u, err := url.Parse(link)
	if err != nil || u.Scheme != "agentsign" || u.Host != "pair" {
		h.t.Fatalf("bad link %q", link)
	}
	q := u.Query()
	if q.Get("v") != "1" || q.Get("name") != "test-relay" || q.Get("url") != "https://signer.test" {
		h.t.Fatalf("bad link fields %q", link)
	}
	key, err := base64.RawURLEncoding.DecodeString(q.Get("key"))
	if err != nil || len(key) != ed25519.PublicKeySize {
		h.t.Fatalf("bad key in link %q", link)
	}
	return key, q.Get("code")
}

func (h *harness) pair() {
	h.t.Helper()
	key, code := h.newLink()
	h.relayPub = key
	st, body := h.raw("POST", "/v1/pair", h.pairBody(code), nil)
	if st != 200 {
		h.t.Fatalf("pair: %d %s", st, body)
	}
	var r struct {
		Relay, RK string
		Protocol  int
	}
	json.Unmarshal(body, &r)
	if r.Relay != "test-relay" || r.RK != RK(key) || r.Protocol != 1 {
		h.t.Fatalf("pair response %s", body)
	}
}

type authOpts struct {
	key   *ecdsa.PrivateKey
	time  int64
	nonce string
	// rk is the relay that the call is for, and version what the device says it runs.
	rk, version string
}

func (h *harness) headers(method, path string, body []byte, o authOpts) http.Header {
	if o.key == nil {
		o.key = h.transport
	}
	if o.time == 0 {
		o.time = time.Now().Unix()
	}
	if o.nonce == "" {
		n := make([]byte, 16)
		rand.Read(n)
		o.nonce = base64.RawURLEncoding.EncodeToString(n)
	}
	if o.rk == "" {
		o.rk = h.s.RK()
	}
	if o.version == "" {
		o.version = "1.0.0+dev"
	}
	ts := strconv.FormatInt(o.time, 10)
	bs := sha256.Sum256(body)
	msg := "agent-sign-phone-v1\n" + o.rk + "\n" + method + "\n" + path + "\n" + ts + "\n" + o.nonce + "\n" + o.version + "\n" + hex.EncodeToString(bs[:])
	sum := sha256.Sum256([]byte(msg))
	der, err := ecdsa.SignASN1(rand.Reader, o.key, sum[:])
	if err != nil {
		h.t.Fatal(err)
	}
	hd := http.Header{}
	hd.Set("Agent-Sign-Time", ts)
	hd.Set("Agent-Sign-Nonce", o.nonce)
	hd.Set("Agent-Sign-Version", o.version)
	hd.Set("Agent-Sign-Auth", base64.StdEncoding.EncodeToString(der))
	return hd
}

// raw sends a request and checks the relay's signature on the response.
func (h *harness) raw(method, path string, body []byte, hd http.Header) (int, []byte) {
	h.t.Helper()
	req, _ := http.NewRequest(method, h.hs.URL+path, bytes.NewReader(body))
	for k, v := range hd {
		req.Header[k] = v
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if resp.Header.Get("Content-Type") != "application/json" {
		h.t.Fatalf("%s %s: content type %q", method, path, resp.Header.Get("Content-Type"))
	}
	sig, err := base64.StdEncoding.DecodeString(resp.Header.Get("Agent-Sign-Signature"))
	if err != nil {
		h.t.Fatalf("%s %s: no signature header", method, path)
	}
	pub := h.relayPub
	if pub == nil {
		pub = h.s.PublicKey()
	}
	if !ed25519.Verify(pub, []byte("agent-sign-relay-v1\n"+path+"\n"+string(b)), sig) {
		h.t.Fatalf("%s %s: relay signature does not verify", method, path)
	}
	return resp.StatusCode, b
}

func (h *harness) do(method, path string, body []byte) (int, []byte) {
	h.t.Helper()
	return h.raw(method, path, body, h.headers(method, path, body, authOpts{}))
}

func (h *harness) pending() []Request {
	h.t.Helper()
	st, b := h.do("GET", "/v1/requests", nil)
	if st != 200 {
		h.t.Fatalf("list: %d %s", st, b)
	}
	var r struct{ Requests []Request }
	if err := json.Unmarshal(b, &r); err != nil {
		h.t.Fatal(err)
	}
	return r.Requests
}

func (h *harness) waitPending(n int) []Request {
	h.t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if rs := h.pending(); len(rs) >= n {
			return rs
		}
		time.Sleep(10 * time.Millisecond)
	}
	h.t.Fatalf("no %d pending requests", n)
	return nil
}

func (h *harness) get(id string) Request {
	h.t.Helper()
	st, b := h.do("GET", "/v1/requests/"+id, nil)
	if st != 200 {
		h.t.Fatalf("get: %d %s", st, b)
	}
	var r Request
	json.Unmarshal(b, &r)
	return r
}

func (h *harness) client() agent.ExtendedAgent {
	h.t.Helper()
	c, err := net.Dial("unix", h.sock)
	if err != nil {
		h.t.Fatal(err)
	}
	h.t.Cleanup(func() { c.Close() })
	return agent.NewClient(c)
}

func sigBlob(t *testing.T, k *ecdsa.PrivateKey, data []byte) string {
	s, err := ssh.NewSignerFromKey(k)
	if err != nil {
		t.Fatal(err)
	}
	sig, err := s.Sign(rand.Reader, data)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(ssh.Marshal(sig))
}

func (h *harness) answer(id string, approve bool, sig string) (int, []byte) {
	h.t.Helper()
	m := map[string]any{"approve": approve}
	if approve {
		m["signature"] = sig
	}
	b, _ := json.Marshal(m)
	return h.do("POST", "/v1/requests/"+id+"/answer", b)
}

type signResult struct {
	sig *ssh.Signature
	err error
}

func asyncSign(c agent.ExtendedAgent, key ssh.PublicKey, data []byte) chan signResult {
	ch := make(chan signResult, 1)
	go func() {
		sig, err := c.Sign(key, data)
		ch <- signResult{sig, err}
	}()
	return ch
}

func waitResult(t *testing.T, ch chan signResult) signResult {
	t.Helper()
	select {
	case r := <-ch:
		return r
	case <-time.After(5 * time.Second):
		t.Fatal("sign did not return")
	}
	return signResult{}
}

func TestAgentProtocol(t *testing.T) {
	h := newHarness(t, nil)
	c := h.client()
	keys, err := c.List()
	if err != nil || len(keys) != 0 {
		t.Fatalf("unpaired list: %v %v", keys, err)
	}
	h.pair()
	keys, err = c.List()
	if err != nil || len(keys) != 2 {
		t.Fatalf("list: %v %v", keys, err)
	}
	// Sorted by name: git, then login.
	if !bytes.Equal(keys[0].Blob, h.gitPub.Marshal()) || keys[0].Comment != "iphone-agent-sign-git" ||
		!bytes.Equal(keys[1].Blob, h.loginPub.Marshal()) || keys[1].Comment != "iphone-agent-sign-login" {
		t.Fatalf("keys: %+v", keys)
	}
	if err := c.Add(agent.AddedKey{PrivateKey: p256(t)}); err == nil {
		t.Error("add was accepted")
	}
	if err := c.Remove(h.loginPub); err == nil {
		t.Error("remove was accepted")
	}
	if err := c.RemoveAll(); err == nil {
		t.Error("remove all was accepted")
	}
	if err := c.Lock([]byte("x")); err == nil {
		t.Error("lock was accepted")
	}
	if _, err := c.Extension("query", nil); !errors.Is(err, agent.ErrExtensionUnsupported) {
		t.Errorf("unknown extension: %v", err)
	}
	other, _ := ssh.NewPublicKey(&p256(t).PublicKey)
	if _, err := c.Sign(other, []byte("x")); err == nil {
		t.Error("sign with an unpaired key was accepted")
	}
	if len(h.pending()) != 0 {
		t.Error("a refused sign made a request")
	}
}

func bindContents(t *testing.T, hostKey ed25519.PrivateKey, sessID, signed []byte, fwd bool) []byte {
	signer, err := ssh.NewSignerFromKey(hostKey)
	if err != nil {
		t.Fatal(err)
	}
	sig, err := signer.Sign(rand.Reader, signed)
	if err != nil {
		t.Fatal(err)
	}
	return ssh.Marshal(struct {
		HostKey []byte
		SessID  []byte
		Sig     []byte
		Fwd     bool
	}{signer.PublicKey().Marshal(), sessID, ssh.Marshal(sig), fwd})
}

func TestSessionBindAndLogin(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	c := h.client()
	_, hostKey, _ := ed25519.GenerateKey(rand.Reader)
	sessID := make([]byte, 32)
	rand.Read(sessID)

	// A signature over another session ID is refused.
	if _, err := c.Extension(extSessionBind, bindContents(t, hostKey, sessID, []byte("other"), false)); err == nil {
		t.Fatal("bad bind accepted")
	}
	if _, err := c.Extension(extSessionBind, []byte("junk")); err == nil {
		t.Fatal("junk bind accepted")
	}
	// A refused bind spoils its connection (see TestRefusedBindStopsSignatures), so start again.
	c = h.client()
	resp, err := c.Extension(extSessionBind, bindContents(t, hostKey, sessID, sessID, true))
	if err != nil || len(resp) != 1 || resp[0] != agentSuccess {
		t.Fatalf("good bind: %v %v", resp, err)
	}

	data := []byte("pretend userauth request")
	ch := asyncSign(c, h.loginPub, data)
	rs := h.waitPending(1)
	r := rs[0]
	if r.Key != "login" || r.State != StatePending || r.Relay != "test-relay" || r.RK != h.s.RK() ||
		r.Data != base64.StdEncoding.EncodeToString(data) ||
		r.PublicKey != base64.StdEncoding.EncodeToString(h.loginPub.Marshal()) || r.Payload != nil || r.Result != nil {
		t.Fatalf("request: %+v", r)
	}
	if len(r.Binds) != 1 || !r.Binds[0].Forwarding || r.Binds[0].SessionID != base64.StdEncoding.EncodeToString(sessID) {
		t.Fatalf("binds: %+v", r.Binds)
	}
	if r.Expires <= r.Created-1 || len(r.ID) != 22 {
		t.Fatalf("times or id: %+v", r)
	}
	st, b := h.answer(r.ID, true, sigBlob(t, h.login, data))
	if st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	res := waitResult(t, ch)
	if res.err != nil {
		t.Fatal(res.err)
	}
	if err := h.loginPub.Verify(data, res.sig); err != nil {
		t.Fatalf("returned signature does not verify: %v", err)
	}
	if got := h.get(r.ID); got.State != StateApproved {
		t.Fatalf("state %s", got.State)
	}
	// A second answer gets 409 and the current request.
	st, b = h.answer(r.ID, false, "")
	var cur Request
	json.Unmarshal(b, &cur)
	if st != 409 || cur.State != StateApproved {
		t.Fatalf("second answer: %d %s", st, b)
	}
	if strings.Contains(h.logs.String(), r.Data) {
		t.Fatal("the log holds the data")
	}
	if !strings.Contains(h.logs.String(), "id="+r.ID) {
		t.Fatal("the log has no line for the request")
	}
}

func TestDeny(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("d"))
	r := h.waitPending(1)[0]
	st, b := h.answer(r.ID, false, "")
	var got Request
	json.Unmarshal(b, &got)
	if st != 200 || got.State != StateDenied || got.Result == nil {
		t.Fatalf("deny: %d %s", st, b)
	}
	if waitResult(t, ch).err == nil {
		t.Fatal("client got a signature after a deny")
	}
}

func TestTimeout(t *testing.T) {
	h := newHarness(t, nil)
	h.s.Timeout = 150 * time.Millisecond
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("t"))
	r := h.waitPending(1)[0]
	if waitResult(t, ch).err == nil {
		t.Fatal("client got a signature after a timeout")
	}
	if got := h.get(r.ID); got.State != StateExpired || got.Result == nil {
		t.Fatalf("state %s", got.State)
	}
	if st, _ := h.answer(r.ID, true, sigBlob(t, h.login, []byte("t"))); st != 409 {
		t.Fatalf("late answer: %d", st)
	}
}

func TestBadAnswerSignature(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	data := []byte("b")
	ch := asyncSign(h.client(), h.loginPub, data)
	r := h.waitPending(1)[0]
	for _, bad := range []string{
		sigBlob(t, h.login, []byte("other data")),
		sigBlob(t, h.git, data),
		"not base64!",
		base64.StdEncoding.EncodeToString([]byte("junk")),
	} {
		if st, b := h.answer(r.ID, true, bad); st != 400 {
			t.Fatalf("bad signature: %d %s", st, b)
		}
	}
	if st, _ := h.do("POST", "/v1/requests/"+r.ID+"/answer", []byte(`{}`)); st != 400 {
		t.Fatal("answer with no approve was accepted")
	}
	if got := h.get(r.ID); got.State != StatePending {
		t.Fatalf("state %s after a bad answer", got.State)
	}
	if st, _ := h.answer(r.ID, true, sigBlob(t, h.login, data)); st != 200 {
		t.Fatal("good answer refused")
	}
	if res := waitResult(t, ch); res.err != nil {
		t.Fatal(res.err)
	}
}

func TestPhoneAuth(t *testing.T) {
	h := newHarness(t, nil)
	// Before pairing every signed call is refused.
	if st, _ := h.do("GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("unpaired: %d", st)
	}
	h.pair()
	path := "/v1/requests"
	hd := h.headers("GET", path, nil, authOpts{})
	if st, _ := h.raw("GET", path, nil, hd); st != 200 {
		t.Fatalf("first use: %d", st)
	}
	if st, _ := h.raw("GET", path, nil, hd); st != 401 {
		t.Fatalf("replayed nonce: %d", st)
	}
	stale := h.headers("GET", path, nil, authOpts{time: time.Now().Unix() - 121})
	if st, _ := h.raw("GET", path, nil, stale); st != 401 {
		t.Fatalf("stale time: %d", st)
	}
	future := h.headers("GET", path, nil, authOpts{time: time.Now().Unix() + 130})
	if st, _ := h.raw("GET", path, nil, future); st != 401 {
		t.Fatalf("future time: %d", st)
	}
	wrong := h.headers("GET", path, nil, authOpts{key: p256(t)})
	if st, _ := h.raw("GET", path, nil, wrong); st != 401 {
		t.Fatalf("wrong transport key: %d", st)
	}
	if st, _ := h.raw("GET", path, nil, nil); st != 401 {
		t.Fatalf("no headers: %d", st)
	}
	// A signature for one path does not work for another.
	other := h.headers("GET", "/v1/requests/x", nil, authOpts{})
	if st, _ := h.raw("GET", path, nil, other); st != 401 {
		t.Fatalf("wrong path: %d", st)
	}
	// The body hash is covered.
	tb := []byte(`{"apns_token":"beef","apns_env":"production"}`)
	th := h.headers("POST", "/v1/token", []byte(`{"apns_token":"dead","apns_env":"production"}`), authOpts{})
	if st, _ := h.raw("POST", "/v1/token", tb, th); st != 401 {
		t.Fatalf("changed body: %d", st)
	}
	if st, b := h.do("POST", "/v1/token", tb); st != 200 || string(b) != `{"ok":true}` {
		t.Fatalf("token: %d %s", st, b)
	}
	ds, err := loadDevices(filepath.Join(h.s.stateDir, "pairing.json"))
	if err != nil || len(ds) != 1 || ds[0].APNsToken != "beef" || ds[0].APNsEnv != "production" {
		t.Fatalf("token not saved: %+v %v", ds, err)
	}
	if st, _ := h.do("GET", "/v1/requests/AAAAAAAAAAAAAAAAAAAAAA", nil); st != 404 {
		t.Fatalf("unknown id: %d", st)
	}
	// TestUnknownPathIsNotSigned covers a path that the API does not have.
	if st, _ := h.do("DELETE", "/v1/requests", nil); st != 405 {
		t.Fatalf("wrong method: %d", st)
	}
}

func TestPairing(t *testing.T) {
	h := newHarness(t, nil)
	key, code := h.newLink()
	h.relayPub = key
	if st, _ := h.raw("POST", "/v1/pair", h.pairBody(base64.RawURLEncoding.EncodeToString(make([]byte, 16))), nil); st != 401 {
		t.Fatalf("wrong code: %d", st)
	}
	// Bad key maps are refused, and the code stays usable.
	edPub, _, _ := ed25519.GenerateKey(rand.Reader)
	sp, _ := ssh.NewPublicKey(edPub)
	good := authorizedLine(h.loginPub, "c")
	tooMany := map[string]string{}
	for i := 0; i < 17; i++ {
		k, _ := ssh.NewPublicKey(&p256(t).PublicKey)
		tooMany["k"+strconv.Itoa(i)] = authorizedLine(k, "c")
	}
	for name, keys := range map[string]map[string]string{
		"ed25519 key":  {"login": authorizedLine(sp, "x")},
		"same blob":    {"login": good, "git": good},
		"upper case":   {"Login": good},
		"long name":    {strings.Repeat("a", 33): good},
		"empty name":   {"": good},
		"no keys":      {},
		"17 keys":      tooMany,
		"with options": {"login": `command="x" ` + good},
		"two lines":    {"login": good + "\n" + good},
	} {
		if st, _ := h.raw("POST", "/v1/pair", h.pairBodyKeys(code, keys), nil); st != 400 {
			t.Fatalf("%s: %d", name, st)
		}
	}
	if st, b := h.raw("POST", "/v1/pair", h.pairBody(code), nil); st != 200 {
		t.Fatalf("pair: %d %s", st, b)
	}
	if st, _ := h.raw("POST", "/v1/pair", h.pairBody(code), nil); st != 401 {
		t.Fatalf("code reused: %d", st)
	}
	fi, err := os.Stat(filepath.Join(h.s.stateDir, "pairing.json"))
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("pairing.json mode: %v %v", fi, err)
	}
	fi, err = os.Stat(filepath.Join(h.s.stateDir, "relay.key"))
	if err != nil || fi.Mode().Perm() != 0o600 || fi.Size() != 32 {
		t.Fatalf("relay.key: %v %v", fi, err)
	}
	// A new link replaces the old code.
	_, c1 := h.newLink()
	_, c2 := h.newLink()
	if st, _ := h.raw("POST", "/v1/pair", h.pairBody(c1), nil); st != 401 {
		t.Fatalf("replaced code: %d", st)
	}
	// An expired code is refused.
	h.s.Now = func() time.Time { return time.Now().Add(11 * time.Minute) }
	if st, _ := h.raw("POST", "/v1/pair", h.pairBody(c2), nil); st != 401 {
		t.Fatalf("expired code: %d", st)
	}
	h.s.Now = time.Now

	// A restart loads the same key and pairing.
	s2, err := New(h.s.cfg, h.s.stateDir, log.New(io.Discard, "", 0))
	if err != nil || s2.RK() != h.s.RK() || len(s2.devices) != 1 {
		t.Fatalf("reload: %v", err)
	}
}

func TestUnpairAndControl(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go h.s.ServeControl(l)
	call := func(cmd string) ControlReply {
		c, err := net.Dial("unix", ctl)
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
	if r := call("pair"); !r.OK || !strings.HasPrefix(r.Link, "agentsign://pair?v=1&name=test-relay&url=https%3A%2F%2Fsigner.test&key=") {
		t.Fatalf("pair: %+v", r)
	}
	if r := call("bogus"); r.OK {
		t.Fatal("bogus command accepted")
	}
	c := h.client()
	ch := asyncSign(c, h.loginPub, []byte("u"))
	r := h.waitPending(1)[0]
	if rep := call("unpair"); !rep.OK {
		t.Fatalf("unpair: %+v", rep)
	}
	if waitResult(t, ch).err == nil {
		t.Fatal("pending request survived unpair")
	}
	if h.s.reqs[r.ID].State != StateFailed {
		t.Fatal("request not failed")
	}
	if keys, _ := c.List(); len(keys) != 0 {
		t.Fatal("keys listed after unpair")
	}
	if _, err := os.Stat(filepath.Join(h.s.stateDir, "pairing.json")); !os.IsNotExist(err) {
		t.Fatal("pairing.json still there")
	}
}

func sshsigData(payload []byte) []byte {
	sum := sha512.Sum512(payload)
	b := []byte("SSHSIG")
	b = sshwire.AppendString(b, []byte("git"))
	b = sshwire.AppendString(b, nil)
	b = sshwire.AppendString(b, []byte("sha512"))
	return sshwire.AppendString(b, sum[:])
}

func TestGitPayload(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	payload := []byte("tree 1234\nauthor A <a@b> 1 +0000\n\nAdd a thing\n")
	c := h.client()
	resp, err := c.Extension(extPayload, ssh.Marshal(struct{ P []byte }{payload}))
	if err != nil || resp[0] != agentSuccess {
		t.Fatalf("payload: %v %v", resp, err)
	}

	// A matching hash gets the payload.
	data := sshsigData(payload)
	ch := asyncSign(c, h.gitPub, data)
	r := h.waitPending(1)[0]
	if r.Key != "git" || r.Payload == nil || *r.Payload != base64.StdEncoding.EncodeToString(payload) || len(r.Binds) != 0 {
		t.Fatalf("git request: %+v", r)
	}
	h.answer(r.ID, true, sigBlob(t, h.git, data))
	if res := waitResult(t, ch); res.err != nil || h.gitPub.Verify(data, res.sig) != nil {
		t.Fatalf("git sign: %v", res.err)
	}

	// Another payload's hash gets null.
	data = sshsigData([]byte("something else"))
	ch = asyncSign(c, h.gitPub, data)
	r = h.waitPending(1)[0]
	if r.Payload != nil {
		t.Fatalf("mismatched payload attached: %+v", r)
	}
	h.answer(r.ID, false, "")
	waitResult(t, ch)
	if strings.Contains(h.logs.String(), "Add a thing") {
		t.Fatal("the log holds the payload")
	}

	// Over 1 MiB is refused.
	if _, err := c.Extension(extPayload, ssh.Marshal(struct{ P []byte }{make([]byte, maxPayload+1)})); err == nil {
		t.Fatal("big payload accepted")
	}
}

// The git wrapper can send the repo's remote after the payload. The request carries it.
func TestGitPayloadRemote(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	c := h.client()
	cases := []struct {
		name, remote string
		want         *string
	}{
		{"clean", "https://github.com/acme/widgets.git", ptr("https://github.com/acme/widgets.git")},
		{"control character", "https://github.com/a\x1b[2J", nil},
		{"bidi override", "https://github.com/\u202eevil", nil},
		{"too long", "https://github.com/" + strings.Repeat("a", maxRemote), nil},
		{"not UTF-8", "https://github.com/\xff", nil},
	}
	for i, tc := range cases {
		payload := []byte("tree 1234\n\nCommit " + strconv.Itoa(i) + "\n")
		resp, err := c.Extension(extPayload, ssh.Marshal(struct{ P, R []byte }{payload, []byte(tc.remote)}))
		if err != nil || resp[0] != agentSuccess {
			t.Fatalf("%s: payload: %v %v", tc.name, resp, err)
		}
		data := sshsigData(payload)
		ch := asyncSign(c, h.gitPub, data)
		r := h.waitPending(1)[0]
		if r.Payload == nil || *r.Payload != base64.StdEncoding.EncodeToString(payload) {
			t.Fatalf("%s: payload lost: %+v", tc.name, r)
		}
		if (r.Remote == nil) != (tc.want == nil) || (r.Remote != nil && *r.Remote != *tc.want) {
			t.Fatalf("%s: remote %v, want %v", tc.name, r.Remote, tc.want)
		}
		h.answer(r.ID, false, "")
		waitResult(t, ch)
	}
	// Bytes after the objects are refused, and so is a string that is cut off.
	good := ssh.Marshal(struct{ P, R, O []byte }{[]byte("p"), []byte("r"), []byte("o")})
	for name, b := range map[string][]byte{
		"trailing string": sshwire.AppendString(bytes.Clone(good), []byte("x")), "trailing byte": append(bytes.Clone(good), 0),
		"short objects": good[:len(good)-1], "short length": good[:len(good)-3],
	} {
		if _, err := c.Extension(extPayload, b); err == nil {
			t.Fatalf("%s accepted", name)
		}
	}
}

// Git objects can come after the remote. The relay passes them on as they are, for this payload
// and this uid only, and a push never has them.
func TestGitPayloadObjects(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	c := h.client()
	ask := func(payload []byte) Request {
		data := sshsigData(payload)
		ch := asyncSign(c, h.gitPub, data)
		r := h.waitPending(1)[0]
		h.answer(r.ID, false, "")
		waitResult(t, ch)
		if r.Payload == nil {
			t.Fatal("the payload is lost")
		}
		return r
	}
	send := func(payload, objects []byte) {
		resp, err := c.Extension(extPayload, ssh.Marshal(struct{ P, R, O []byte }{payload, nil, objects}))
		if err != nil || resp[0] != agentSuccess {
			t.Fatalf("payload: %v %v", resp, err)
		}
	}
	junk := []byte("tree 3\x00\xff\x00\n not a git object")
	for _, tc := range []struct {
		name    string
		objects []byte
		want    bool
	}{
		{"any bytes", junk, true},
		{"none", nil, false},
		{"the most", bytes.Repeat([]byte{7}, maxObjects), true},
		{"too large", make([]byte, maxObjects+1), false},
	} {
		payload := []byte("tree 1234\n\n" + tc.name + "\n")
		send(payload, tc.objects)
		r := ask(payload)
		if (r.Objects != nil) != tc.want || (tc.want && *r.Objects != base64.StdEncoding.EncodeToString(tc.objects)) {
			t.Fatalf("%s: wrong objects", tc.name)
		}
		if r.Remote != nil {
			t.Fatalf("%s: remote %q from an empty one", tc.name, *r.Remote)
		}
	}
	// The largest payload with the largest objects still fits into one message.
	send(make([]byte, maxPayload), make([]byte, maxObjects))

	// Another payload gets no objects of the first one, and the last message about a payload counts.
	a, b := []byte("tree a\n"), []byte("tree b\n")
	send(a, junk)
	send(b, nil)
	if ask(a).Objects == nil || ask(b).Objects != nil {
		t.Fatal("the objects are not bound to their payload")
	}
	send(a, nil)
	if ask(a).Objects != nil {
		t.Fatal("old objects stayed")
	}
	if strings.Contains(h.logs.String(), "not a git object") {
		t.Fatal("the log holds the objects")
	}
}

// Only the newest payloads of a uid keep their objects. The older ones stay without them.
func TestGitObjectsPerUID(t *testing.T) {
	s := &Server{payloads: map[uint32]map[[sha512.Size]byte]payloadEntry{}}
	now := time.Now()
	s.Now = func() time.Time { return now }
	put := func(uid uint32, name string) {
		now = now.Add(time.Millisecond)
		st := &agentConn{caller: caller.Info{UID: uid}}
		if r := s.storePayload(st, ssh.Marshal(struct{ P, R, O []byte }{[]byte(name), nil, []byte("o")})); r[0] != agentSuccess {
			t.Fatal("refused")
		}
	}
	has := func(uid uint32, name string) bool { return s.payloads[uid][sha512.Sum512([]byte(name))].objects != nil }
	put(1, "other uid")
	for i := range maxObjectsUID + 2 {
		put(0, strconv.Itoa(i))
	}
	put(0, strconv.Itoa(maxObjectsUID+1)) // the same one again takes no other's place
	for i := range maxObjectsUID + 2 {
		if has(0, strconv.Itoa(i)) != (i >= 2) {
			t.Errorf("payload %d: objects %v", i, has(0, strconv.Itoa(i)))
		}
	}
	if len(s.payloads[0]) != maxObjectsUID+2 || !has(1, "other uid") {
		t.Fatal("a payload is lost")
	}
}

func ptr(s string) *string { return &s }

func TestRateLimit(t *testing.T) {
	// rate.max 4 gives each uid 2 requests in the window.
	h := newHarness(t, func(c *Config) { c.Rate.Max = 4 })
	h.s.Timeout = 50 * time.Millisecond
	var mu sync.Mutex
	notes := 0
	h.s.Notify = func(string) { mu.Lock(); notes++; mu.Unlock() }
	h.pair()
	c := h.client()
	for i := 0; i < 2; i++ {
		if _, err := c.Sign(h.loginPub, []byte("r")); err == nil {
			t.Fatal("expected expiry")
		}
	}
	// This uid is at its own cap. Refusals are immediate and do not count.
	for i := 0; i < 2; i++ {
		start := time.Now()
		if _, err := c.Sign(h.loginPub, []byte("r")); err == nil {
			t.Fatal("over the uid limit was accepted")
		}
		if time.Since(start) > 40*time.Millisecond {
			t.Fatal("refusal was not immediate")
		}
	}
	if !strings.Contains(h.logs.String(), "refused(rate limit for uid)") {
		t.Fatal("no log line for the uid refusal")
	}

	// Another uid still gets the slots that are left.
	h.s.mu.Lock()
	now := h.s.Now()
	if why := h.s.rateAllowLocked(now, 4242); why != "" {
		t.Fatalf("other uid refused: %s", why)
	}
	if why := h.s.rateAllowLocked(now, 4343); why != "" {
		t.Fatalf("third uid refused: %s", why)
	}
	// Now the total cap is full, for every uid.
	for i := 0; i < 2; i++ {
		if why := h.s.rateAllowLocked(now, 4444); why != "rate limit" {
			t.Fatalf("total cap: got %q", why)
		}
	}
	h.s.mu.Unlock()

	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	defer mu.Unlock()
	// One for the first uid's own cap, and one for the total cap.
	if notes != 2 {
		t.Fatalf("ntfy messages: %d, want 2", notes)
	}
}

func TestRateMaxUID(t *testing.T) {
	for _, c := range []struct{ max, want int }{{1, 1}, {2, 1}, {3, 1}, {20, 10}, {21, 10}} {
		s := &Server{rateMax: c.max}
		if got := s.rateMaxUID(); got != c.want {
			t.Errorf("rate.max %d: uid cap %d, want %d", c.max, got, c.want)
		}
	}
}

func TestPendingPerUID(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	var chs []chan signResult
	for i := 0; i < maxPendingPerUID; i++ {
		chs = append(chs, asyncSign(h.client(), h.loginPub, []byte{byte(i)}))
	}
	rs := h.waitPending(maxPendingPerUID)
	start := time.Now()
	if _, err := h.client().Sign(h.loginPub, []byte("4")); err == nil || time.Since(start) > time.Second {
		t.Fatal("fourth pending request for one uid was accepted")
	}
	for _, r := range rs {
		h.answer(r.ID, false, "")
	}
	for _, ch := range chs {
		waitResult(t, ch)
	}
	// Oldest first.
	for i := 1; i < len(rs); i++ {
		if rs[i].Created < rs[i-1].Created {
			t.Fatal("list not oldest first")
		}
	}
}

func TestAllowFrom(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.AllowFrom = []string{"10.0.0.2"} })
	st, b := h.raw("POST", "/v1/pair", []byte(`{}`), nil)
	if st != 403 || !strings.Contains(string(b), "error") {
		t.Fatalf("allow_from: %d %s", st, b)
	}
}

func TestPush(t *testing.T) {
	h := newHarness(t, nil)
	fp := &fakePusher{ch: make(chan string, 1)}
	h.s.Push = fp
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("p"))
	r := h.waitPending(1)[0]
	select {
	case got := <-fp.ch:
		if got != "development abcd "+r.ID+" "+h.s.RK() {
			t.Fatalf("push %q", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("no push")
	}
	h.answer(r.ID, false, "")
	waitResult(t, ch)
}

func TestAnyKeyName(t *testing.T) {
	h := newHarness(t, nil)
	key, code := h.newLink()
	h.relayPub = key
	work := p256(t)
	workPub, _ := ssh.NewPublicKey(&work.PublicKey)
	body := h.pairBodyKeys(code, map[string]string{
		"login": authorizedLine(h.loginPub, "iphone-agent-sign-login"),
		"git":   authorizedLine(h.gitPub, "iphone-agent-sign-git"),
		"work":  authorizedLine(workPub, "iphone-agent-sign-work"),
	})
	if st, b := h.raw("POST", "/v1/pair", body, nil); st != 200 {
		t.Fatalf("pair: %d %s", st, b)
	}
	c := h.client()
	keys, err := c.List()
	if err != nil || len(keys) != 3 || keys[2].Comment != "iphone-agent-sign-work" || !bytes.Equal(keys[2].Blob, workPub.Marshal()) {
		t.Fatalf("list: %v %v", keys, err)
	}
	data := []byte("work data")
	ch := asyncSign(c, workPub, data)
	r := h.waitPending(1)[0]
	if r.Key != "work" || r.Payload != nil {
		t.Fatalf("request: %+v", r)
	}
	h.answer(r.ID, true, sigBlob(t, work, data))
	if res := waitResult(t, ch); res.err != nil || workPub.Verify(data, res.sig) != nil {
		t.Fatalf("work sign: %v", res.err)
	}

	// An sshsig payload attaches for any key name, not only git.
	payload := []byte("a file to sign")
	if _, err := c.Extension(extPayload, ssh.Marshal(struct{ P []byte }{payload})); err != nil {
		t.Fatal(err)
	}
	data = sshsigData(payload)
	ch = asyncSign(c, workPub, data)
	r = h.waitPending(1)[0]
	if r.Key != "work" || r.Payload == nil || *r.Payload != base64.StdEncoding.EncodeToString(payload) {
		t.Fatalf("work sshsig request: %+v", r)
	}
	h.answer(r.ID, false, "")
	waitResult(t, ch)
}

// The pairing link carries local_url only when the config sets it.
func TestPairLinkLocalURL(t *testing.T) {
	for _, local := range []string{"", "http://127.0.0.1:7443"} {
		h := newHarness(t, func(c *Config) { c.Listen = "127.0.0.1:7443"; c.LocalURL = local })
		link, err := h.s.NewPairLink()
		if err != nil {
			t.Fatal(err)
		}
		u, err := url.Parse(link)
		if err != nil {
			t.Fatal(err)
		}
		if got := u.Query().Get("local"); got != local {
			t.Fatalf("local = %q, want %q (link %q)", got, local, link)
		}
		if _, has := u.Query()["local"]; has != (local != "") {
			t.Fatalf("local present = %v in %q", has, link)
		}
	}
}
