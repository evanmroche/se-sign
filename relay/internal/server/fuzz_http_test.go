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
// phone. The relay must not panic, and must answer in JSON with no server error.
func FuzzHTTP(f *testing.F) {
	cfg := Config{Name: "test-relay", URL: "https://signer.test", Listen: "127.0.0.1:0"}
	s, err := New(cfg, f.TempDir(), log.New(io.Discard, "", 0))
	if err != nil {
		f.Fatal(err)
	}
	h := s.Handler()
	key := func() *ecdsa.PrivateKey {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			f.Fatal(err)
		}
		return k
	}
	transport := key()
	pub, err := ssh.NewPublicKey(&key().PublicKey)
	if err != nil {
		f.Fatal(err)
	}
	link, err := s.NewPairLink()
	if err != nil {
		f.Fatal(err)
	}
	u, err := url.Parse(link)
	if err != nil {
		f.Fatal(err)
	}
	pair, _ := json.Marshal(map[string]any{
		"code": u.Query().Get("code"), "device": "phone", "apns_token": "", "apns_env": "development",
		"transport_key": x963(&transport.PublicKey), "keys": map[string]string{"git": authorizedLine(pub, "git")},
	})
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("POST", "/v1/pair", bytes.NewReader(pair)))
	if w.Code != 200 {
		f.Fatalf("pair: %d %s", w.Code, w.Body)
	}
	devices := s.devices

	id := strings.Repeat("A", 22)
	for _, c := range []struct{ method, path, body string }{
		{"GET", "/v1/requests", ""},
		{"GET", "/v1/requests/" + id, ""},
		{"POST", "/v1/requests/" + id + "/answer", `{"approve":false}`},
		{"POST", "/v1/requests/" + id + "/answer", `{"approve":true,"signature":"AAAA"}`},
		{"POST", "/v1/token", `{"apns_token":"abcd","apns_env":"development"}`},
		{"POST", "/v1/presence", `{"active":true,"keys":["git"]}`},
		{"POST", "/v1/keys", `{"keys":{"git":"` + authorizedLine(pub, "git") + `"}}`},
		{"POST", "/v1/pair", string(pair)},
		{"DELETE", "/v1/device", ""},
		{"GET", "/v1/requests/a\nb", ""},
	} {
		f.Add(true, c.method, c.path, []byte(c.body))
		f.Add(false, c.method, c.path, []byte(c.body))
	}
	f.Fuzz(func(t *testing.T, signed bool, method, path string, body []byte) {
		req := httptest.NewRequest("GET", "/", bytes.NewReader(body))
		req.Method, req.URL, req.Header = method, &url.URL{Path: path}, http.Header{}
		if signed {
			n := make([]byte, 16)
			rand.Read(n)
			nonce, ts := base64.RawURLEncoding.EncodeToString(n), strconv.FormatInt(time.Now().Unix(), 10)
			bs := sha256.Sum256(body)
			sum := sha256.Sum256([]byte(strings.Join([]string{"se-sign-phone-v1", method, path, ts, nonce, hex.EncodeToString(bs[:])}, "\n")))
			der, err := ecdsa.SignASN1(rand.Reader, transport, sum[:])
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("SE-Sign-Time", ts)
			req.Header.Set("SE-Sign-Nonce", nonce)
			req.Header.Set("SE-Sign-Auth", base64.StdEncoding.EncodeToString(der))
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code >= 500 || !json.Valid(w.Body.Bytes()) {
			t.Fatalf("%q %q: %d %q", method, path, w.Code, w.Body)
		}
		// No input changes the next one: put the pairing back, and forget the nonce.
		s.mu.Lock()
		defer s.mu.Unlock()
		s.devices = devices
		clear(s.nonces)
	})
}
