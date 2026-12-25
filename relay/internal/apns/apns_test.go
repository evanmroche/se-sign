package apns

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func testKey(t *testing.T) *ecdsa.PrivateKey {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	pk, err := ParseKey(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	if err != nil {
		t.Fatal(err)
	}
	return pk
}

func TestJWT(t *testing.T) {
	k := testKey(t)
	now := time.Unix(1797465600, 0)
	tok, err := MakeJWT(k, "ABC123DEFG", "ABCDE12345", now)
	if err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(tok, ".")
	if len(parts) != 3 {
		t.Fatalf("parts: %d", len(parts))
	}
	dec := base64.RawURLEncoding
	var h map[string]any
	hb, _ := dec.DecodeString(parts[0])
	if err := json.Unmarshal(hb, &h); err != nil || h["alg"] != "ES256" || h["kid"] != "ABC123DEFG" || len(h) != 2 {
		t.Fatalf("header: %s", hb)
	}
	var c map[string]any
	cb, _ := dec.DecodeString(parts[1])
	if err := json.Unmarshal(cb, &c); err != nil || c["iss"] != "ABCDE12345" || c["iat"] != float64(1797465600) || len(c) != 2 {
		t.Fatalf("claims: %s", cb)
	}
	sig, err := dec.DecodeString(parts[2])
	if err != nil || len(sig) != 64 {
		t.Fatalf("signature length %d, err %v", len(sig), err)
	}
	sum := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	r := new(big.Int).SetBytes(sig[:32])
	s := new(big.Int).SetBytes(sig[32:])
	if !ecdsa.Verify(&k.PublicKey, sum[:], r, s) {
		t.Fatal("JWT signature does not verify")
	}
}

func TestTokenRenewal(t *testing.T) {
	c := New(testKey(t), "K", "T", "com.example.agentsign")
	now := time.Unix(1000, 0)
	c.Now = func() time.Time { return now }
	a, _ := c.Token()
	now = now.Add(49 * time.Minute)
	b, _ := c.Token()
	if a != b {
		t.Fatal("token renewed too early")
	}
	now = now.Add(2 * time.Minute)
	d, _ := c.Token()
	if d == a {
		t.Fatal("token not renewed after 50 minutes")
	}
}

func TestSend(t *testing.T) {
	k := testKey(t)
	type got struct {
		r    *http.Request
		body []byte
	}
	ch := make(chan got, 1)
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		ch <- got{r, b}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()

	c := New(k, "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	c.ProdURL = "https://invalid.example"
	c.HTTP = srv.Client()
	n := Notification{ID: "abcdefghijklmnopqrstuv", RK: "0011223344556677", RelayName: "build-vm", Expires: 1797465660}
	if err := c.Send(context.Background(), "development", "deadbeef", n); err != nil {
		t.Fatal(err)
	}
	g := <-ch
	if g.r.ProtoMajor != 2 {
		t.Errorf("proto %s, want HTTP/2", g.r.Proto)
	}
	if g.r.URL.Path != "/3/device/deadbeef" || g.r.Method != "POST" {
		t.Errorf("path %s %s", g.r.Method, g.r.URL.Path)
	}
	want := map[string]string{
		"Apns-Topic":       "com.example.agentsign",
		"Apns-Push-Type":   "alert",
		"Apns-Priority":    "10",
		"Apns-Expiration":  "1797465660",
		"Apns-Collapse-Id": n.ID,
	}
	for h, v := range want {
		if g.r.Header.Get(h) != v {
			t.Errorf("%s = %q, want %q", h, g.r.Header.Get(h), v)
		}
	}
	if !strings.HasPrefix(g.r.Header.Get("Authorization"), "bearer ") {
		t.Errorf("authorization %q", g.r.Header.Get("Authorization"))
	}
	var p map[string]any
	if err := json.Unmarshal(g.body, &p); err != nil {
		t.Fatal(err)
	}
	a := p["aps"].(map[string]any)
	al := a["alert"].(map[string]any)
	if al["title"] != "Agent Sign" || al["body"] != "New request from build-vm" || a["sound"] != "default" ||
		a["mutable-content"] != float64(1) || a["interruption-level"] != "time-sensitive" ||
		a["category"] != "SIGN_REQUEST" || a["thread-id"] != "agent-sign" || p["rid"] != n.ID || p["rk"] != n.RK {
		t.Errorf("body %s", g.body)
	}
}

// A hung first attempt is retried on a new connection, inside the caller's deadline.
func TestSendRetriesAHungConnection(t *testing.T) {
	var calls atomic.Int32
	release := make(chan struct{})
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			select { // the first attempt never gets an answer
			case <-r.Context().Done():
			case <-release:
			}
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	defer close(release)
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	c := New(k, "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	c.HTTP = srv.Client()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	start := time.Now()
	if err := c.Send(ctx, "development", "tok", Notification{ID: "id", RK: "rk", RelayName: "r", Expires: 1}); err != nil {
		t.Fatalf("send: %v", err)
	}
	if calls.Load() != 2 || time.Since(start) > 12*time.Second {
		t.Fatalf("calls=%d after %v", calls.Load(), time.Since(start))
	}
}

// A clear push is a background push at priority 5, with only the request id and relay.
func TestClearIsABackgroundPush(t *testing.T) {
	var hdr http.Header
	var body []byte
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hdr = r.Header.Clone()
		body, _ = io.ReadAll(r.Body)
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	c := New(k, "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	c.HTTP = srv.Client()
	if err := c.Clear(context.Background(), "development", "tok", Notification{ID: "rid1", RK: "rk1"}); err != nil {
		t.Fatal(err)
	}
	if hdr.Get("apns-push-type") != "background" || hdr.Get("apns-priority") != "5" || hdr.Get("apns-topic") != "com.example.agentsign" {
		t.Fatalf("headers %v", hdr)
	}
	if string(body) != `{"aps":{"content-available":1},"clear":"rid1","rk":"rk1"}` {
		t.Fatalf("body %s", body)
	}
}
