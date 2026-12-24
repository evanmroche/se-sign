package server

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

// FuzzHTTP sends any call to the phone's API, with and without a good signature by a paired
// phone. A signature request and a certificate request wait for an answer, and the pairing code
// is valid. The relay must not panic, and must answer in JSON with no server error.
//
// The keys and the clock are fixed: each fuzz worker runs the setup again, and the signatures in
// the seeds must be good there too.
func FuzzHTTP(f *testing.F) {
	cfg := Config{Name: "test-relay", URL: "https://signer.test", Listen: "127.0.0.1:0",
		APNs: &APNsConfig{KeyID: "K", TeamID: "T", Topic: "com.example.agentsign"}}
	s, err := New(cfg, f.TempDir(), log.New(io.Discard, "", 0))
	if err != nil {
		f.Fatal(err)
	}
	now := time.Unix(1_800_000_000, 0)
	s.Now = func() time.Time { return now }
	h := s.Handler()
	key := func(n byte) *ecdsa.PrivateKey {
		k, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), bytes.Repeat([]byte{n}, 32))
		if err != nil {
			f.Fatal(err)
		}
		return k
	}
	transport := key(1)
	signer, err := ssh.NewSignerFromKey(key(2))
	if err != nil {
		f.Fatal(err)
	}
	pub := signer.PublicKey()
	code := bytes.Repeat([]byte{3}, 16)
	s.code, s.codeExp = code, now.Add(time.Minute)
	pair, _ := json.Marshal(map[string]any{
		"code": base64.RawURLEncoding.EncodeToString(code), "device": "phone", "apns_token": "", "apns_env": "development",
		"transport_key": x963(&transport.PublicKey), "keys": map[string]string{"git": authorizedLine(pub, "git")},
	})
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("POST", "/v1/pair", bytes.NewReader(pair)))
	if w.Code != 200 {
		f.Fatalf("pair: %d %s", w.Code, w.Body)
	}
	devices := s.devices

	// The two pending requests: a signature over data, and a certificate for the same key.
	data := []byte("data to sign")
	id, sigID, certID := strings.Repeat("A", 22), strings.Repeat("B", 21)+"A", strings.Repeat("C", 21)+"A"
	pending := func(id string, data []byte, cert bool) *request {
		r := &request{
			Request: Request{
				ID: id, Relay: cfg.Name, RK: s.rk, State: StatePending, Created: now.Unix(), Expires: now.Unix() + 60,
				Key: "git", Device: "phone", Binds: []Bind{},
				PublicKey: base64.StdEncoding.EncodeToString(pub.Marshal()), Data: base64.StdEncoding.EncodeToString(data),
			},
			pub: pub, tk: devices[0].tkRaw, data: data, cert: cert,
		}
		r.group = &reqGroup{members: []*request{r}, done: make(chan struct{})}
		return r
	}
	// reset gives each input the same start.
	reset := func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.devices = devices
		s.code, s.codeExp = code, now.Add(time.Minute)
		s.reqs = map[string]*request{sigID: pending(sigID, data, false), certID: pending(certID, pub.Marshal(), true)}
		clear(s.nonces)
	}
	call := func(signed bool, method, path string, body []byte) *httptest.ResponseRecorder {
		req := httptest.NewRequest("GET", "/", bytes.NewReader(body))
		req.Method, req.URL, req.Header = method, &url.URL{Path: path}, http.Header{}
		if signed {
			n := make([]byte, 16)
			rand.Read(n)
			nonce, ts := base64.RawURLEncoding.EncodeToString(n), strconv.FormatInt(now.Unix(), 10)
			bs := sha256.Sum256(body)
			sum := sha256.Sum256([]byte(strings.Join([]string{"agent-sign-phone-v1", s.rk, method, path, ts, nonce, "1.0.0+dev", hex.EncodeToString(bs[:])}, "\n")))
			der, err := ecdsa.SignASN1(rand.Reader, transport, sum[:])
			if err != nil {
				panic(err) // a P-256 key always signs
			}
			req.Header.Set("Agent-Sign-Time", ts)
			req.Header.Set("Agent-Sign-Nonce", nonce)
			req.Header.Set("Agent-Sign-Version", "1.0.0+dev")
			req.Header.Set("Agent-Sign-Auth", base64.StdEncoding.EncodeToString(der))
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		return w
	}

	approve := func(blob []byte) string {
		return `{"approve":true,"signature":"` + base64.StdEncoding.EncodeToString(blob) + `"}`
	}
	sig, err := signer.Sign(rand.Reader, data)
	if err != nil {
		f.Fatal(err)
	}
	until := now.Unix() + 100
	cert := &ssh.Certificate{
		Key: pub, CertType: ssh.UserCert, ValidPrincipals: []string{"agent-sign-" + cfg.Name},
		KeyId:      "agent-sign " + cfg.Name + " req=" + certID + " until=" + strconv.FormatInt(until, 10) + " once",
		ValidAfter: uint64(now.Unix() - 60), ValidBefore: uint64(until),
		Permissions: ssh.Permissions{Extensions: map[string]string{"permit-pty": ""}},
	}
	if err := cert.SignCert(rand.Reader, signer); err != nil {
		f.Fatal(err)
	}
	for _, c := range []struct {
		method, path, body string
		status             int // of the signed call. 0: not checked here
	}{
		{"GET", "/v1/requests", "", 200},
		{"GET", "/v1/requests/" + id, "", 404},
		{"GET", "/v1/requests/" + sigID, "", 200},
		{"POST", "/v1/requests/" + id + "/answer", `{"approve":false}`, 404},
		{"POST", "/v1/requests/" + sigID + "/answer", `{"approve":false}`, 200},
		{"POST", "/v1/requests/" + sigID + "/answer", `{"approve":true,"signature":"AAAA"}`, 400},
		{"POST", "/v1/requests/" + sigID + "/answer", approve(ssh.Marshal(sig)), 200},
		{"POST", "/v1/requests/" + certID + "/answer", approve(ssh.Marshal(sig)), 400},
		{"POST", "/v1/requests/" + certID + "/answer", approve(cert.Marshal()), 200},
		{"POST", "/v1/token", `{"apns_token":"abcd","apns_env":"development"}`, 0},
		{"POST", "/v1/token", `{"apns_token":"abcd","apns_env":"production","notify_key":"` + strings.Repeat("A", 43) + `=",` +
			`"app":{"channel":"testflight","build":"1234.0","ends":1800000000}}`, 200},
		{"POST", "/v1/token", `{"apns_token":"","apns_env":"production"}`, 200},
		{"POST", "/v1/token", `{"apns_token":"abcd","apns_env":"production","notify_key":"AAAA"}`, 400},
		{"POST", "/v1/presence", `{"active":true,"keys":["git"]}`, 0},
		{"POST", "/v1/keys", `{"keys":{"git":"` + authorizedLine(pub, "git") + `"}}`, 0},
		{"POST", "/v1/pair", string(pair), 200},
		{"DELETE", "/v1/device", "", 0},
		{"GET", "/v1/status", "", 200},
		{"POST", "/v1/update", "", 409},
		{"POST", "/v1/update", "{}", 400},
		{"GET", "/v1/requests/a\nb", "", 0},
	} {
		// These answers prove that the inputs get to the code behind the first checks.
		reset()
		if w := call(true, c.method, c.path, []byte(c.body)); c.status != 0 && w.Code != c.status {
			f.Fatalf("%s %s %s: %d %s, want %d", c.method, c.path, c.body, w.Code, w.Body, c.status)
		}
		f.Add(true, c.method, c.path, []byte(c.body))
		f.Add(false, c.method, c.path, []byte(c.body))
	}
	f.Fuzz(func(t *testing.T, signed bool, method, path string, body []byte) {
		reset()
		w := call(signed, method, path, body)
		if w.Code >= 500 || !json.Valid(w.Body.Bytes()) {
			t.Fatalf("%q %q: %d %q", method, path, w.Code, w.Body)
		}
	})
}
