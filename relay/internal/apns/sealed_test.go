package apns

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// gotPush is one push at the fake APNs.
type gotPush struct {
	header http.Header
	body   string
}

// recorder answers 503 to the first fails pushes, and 200 after that. next returns each push.
func recorder(t *testing.T, fails int) (srv *httptest.Server, next func() gotPush) {
	t.Helper()
	ch := make(chan gotPush, 10)
	n := 0
	srv = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		ch <- gotPush{r.Header.Clone(), string(b)}
		if n++; n <= fails {
			w.WriteHeader(http.StatusServiceUnavailable)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, func() gotPush {
		t.Helper()
		select {
		case p := <-ch:
			return p
		case <-time.After(5 * time.Second):
			t.Fatal("no push")
			return gotPush{}
		}
	}
}

func clientFor(t *testing.T, srv *httptest.Server, keyID string) *Client {
	c := New(testKey(t), keyID, "TEAM", "com.example.agentsign")
	c.ProdURL, c.DevURL, c.HTTP = srv.URL, srv.URL, srv.Client()
	return c
}

// Apple gets the fixed text and the blob, and nothing that names the request or the relay. A second
// try has the same collapse ID, so it makes no second banner.
func TestSealedPush(t *testing.T) {
	srv, next := recorder(t, 1)
	c := clientFor(t, srv, "KID")
	blob := []byte(strings.Repeat("s", 156))
	n := Notification{ID: "abcdefghijklmnopqrstuv", RK: "0011223344556677", RelayName: "build-vm", Expires: 1797465660, Blob: blob}
	if err := c.Send(context.Background(), "production", "beef", n); err != nil {
		t.Fatal(err)
	}
	b64 := base64.StdEncoding.EncodeToString(blob)
	first, second := next(), next()
	want := `{"aps":{"alert":{"title":"Agent Sign","body":"A request is waiting. Open Agent Sign."},"sound":"default","mutable-content":1,` +
		`"interruption-level":"time-sensitive","category":"SIGN_REQUEST","thread-id":"agent-sign"},"b":"` + b64 + `"}`
	if first.body != want {
		t.Errorf("got\n%s\nwant\n%s", first.body, want)
	}
	// base64url of the SHA-256 of 156 times "s", cut to 32 characters.
	const collapse = "PgYTHtNylNCaeDRKRrMytnc3yEtQ-g3-"
	if first.header.Get("apns-collapse-id") != collapse || second.header.Get("apns-collapse-id") != collapse || second.body != first.body {
		t.Errorf("collapse IDs %q and %q", first.header.Get("apns-collapse-id"), second.header.Get("apns-collapse-id"))
	}
	if first.header.Get("apns-expiration") != "1797465660" || first.header.Get("apns-push-type") != "alert" {
		t.Errorf("headers %v", first.header)
	}

	if err := c.Clear(context.Background(), "production", "beef", n); err != nil {
		t.Fatal(err)
	}
	clr := next()
	if clr.body != `{"aps":{"content-available":1},"b":"`+b64+`"}` || clr.header.Get("apns-push-type") != "background" || clr.header.Get("apns-collapse-id") != collapse {
		t.Errorf("clear push %s %v", clr.body, clr.header)
	}
	for _, p := range []gotPush{first, clr} {
		all, _ := json.Marshal(p.header)
		for _, secret := range []string{n.ID, n.RK, n.RelayName} {
			if strings.Contains(p.body+string(all), secret) {
				t.Errorf("%q goes to Apple: %s %s", secret, p.body, all)
			}
		}
	}
}

// An app from before the sealed push reads this form. The clear push has a collapse ID of its own:
// with the ID of the alert, Apple could keep only one of the two.
func TestOldPush(t *testing.T) {
	srv, next := recorder(t, 0)
	c := clientFor(t, srv, "KID")
	n := Notification{ID: "abcdefghijklmnopqrstuv", RK: "0011223344556677", RelayName: "build-vm", Expires: 1797465660}
	if err := errors.Join(c.Send(context.Background(), "production", "beef", n), c.Clear(context.Background(), "production", "beef", n)); err != nil {
		t.Fatal(err)
	}
	for _, want := range []struct{ kind, collapse, body string }{
		{"alert", n.ID, `{"aps":{"alert":{"title":"Agent Sign","body":"New request from build-vm"},"sound":"default","mutable-content":1,` +
			`"interruption-level":"time-sensitive","category":"SIGN_REQUEST","thread-id":"agent-sign"},"rid":"abcdefghijklmnopqrstuv","rk":"0011223344556677","exp":1797465660}`},
		{"background", n.ID + "-clear", `{"aps":{"content-available":1},"clear":"abcdefghijklmnopqrstuv","rk":"0011223344556677"}`},
	} {
		p := next()
		if p.body != want.body || p.header.Get("apns-collapse-id") != want.collapse || p.header.Get("apns-push-type") != want.kind {
			t.Errorf("got %s %v\nwant %+v", p.body, p.header, want)
		}
	}
}

// Two keys: each environment has its own host and its own key.
func TestByEnv(t *testing.T) {
	prod, nextProd := recorder(t, 0)
	dev, nextDev := recorder(t, 0)
	p, d := clientFor(t, prod, "PRODKEY"), clientFor(t, dev, "DEVKEY")
	p.DevURL, d.ProdURL = "https://invalid.example", "https://invalid.example"
	e := ByEnv{Production: p, Development: d}
	keyID := func(g gotPush) string {
		tok := strings.TrimPrefix(g.header.Get("authorization"), "bearer ")
		b, _ := base64.RawURLEncoding.DecodeString(strings.Split(tok, ".")[0])
		var h struct{ Kid string }
		json.Unmarshal(b, &h)
		return h.Kid
	}
	for env, c := range map[string]struct {
		next func() gotPush
		kid  string
	}{"production": {nextProd, "PRODKEY"}, "development": {nextDev, "DEVKEY"}} {
		for _, send := range []func(context.Context, string, string, Notification) error{e.Send, e.Clear} {
			if err := send(context.Background(), env, "beef", Notification{ID: "id"}); err != nil {
				t.Fatalf("%s: %v", env, err)
			}
			if got := keyID(c.next()); got != c.kid {
				t.Errorf("%s: key %s", env, got)
			}
		}
	}
	// A key that did not load gives an error. The other key does not stand in for it.
	e.Development = nil
	for _, send := range []func(context.Context, string, string, Notification) error{e.Send, e.Clear} {
		if err := send(context.Background(), "development", "beef", Notification{ID: "id"}); err == nil || !strings.Contains(err.Error(), "key for development") {
			t.Errorf("no key: %v", err)
		}
	}
	if err := e.Send(context.Background(), "production", "beef", Notification{ID: "id"}); err != nil {
		t.Error(err)
	}
}
