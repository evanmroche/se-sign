package phone

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

// TestAuthText pins the signed text, as docs/design.md writes it.
func TestAuthText(t *testing.T) {
	const want = "agent-sign-phone-v1\n0123456789abcdef\nGET\n/v1/requests\n1797465600\nbm9uY2U\n1.4.0+dev\n" +
		"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	if got := string(AuthText("0123456789abcdef", "GET", "/v1/requests", "1797465600", "bm9uY2U", "1.4.0+dev", nil)); got != want {
		t.Errorf("got %q, want %q", got, want)
	}
}

// TestPairChecksTheBody checks that the phone refuses a pairing when the relay took another body.
func TestPairChecksTheBody(t *testing.T) {
	p, err := New()
	if err != nil {
		t.Fatal(err)
	}
	pub, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	var answer func(body []byte) string
	hs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		out := fmt.Sprintf(`{"relay":"fake","rk":%q,"protocol":1%s}`, p.Relay.RK(), answer(body))
		w.Header().Set("Agent-Sign-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte("agent-sign-relay-v1\n/v1/pair\n"+out))))
		io.WriteString(w, out)
	}))
	defer hs.Close()
	p.Relay = Relay{Name: "fake", URL: hs.URL, Key: pub}
	sum := func(b []byte) string { return fmt.Sprintf(`,"body_sha256":"%x"`, sha256.Sum256(b)) }
	for name, c := range map[string]struct {
		answer func([]byte) string
		ok     bool
	}{
		"the same body": {sum, true},
		"no hash":       {func([]byte) string { return "" }, false},
		"another body":  {func(b []byte) string { return sum(append(b, ' ')) }, false},
	} {
		answer = c.answer
		if err := p.Pair("code", "e2e"); (err == nil) != c.ok {
			t.Errorf("%s: %v", name, err)
		}
	}
}

// TestUnsignedAnswerIsDropped checks that the phone takes no answer from another key.
func TestUnsignedAnswerIsDropped(t *testing.T) {
	p, err := New()
	if err != nil {
		t.Fatal(err)
	}
	pub, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	const out = `{"requests":[]}`
	hs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Agent-Sign-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte("agent-sign-relay-v1\n/v1/requests\n"+out))))
		io.WriteString(w, out)
	}))
	defer hs.Close()
	p.Relay = Relay{Name: "fake", URL: hs.URL, Key: pub}
	if _, err := p.Pending(); err != nil {
		t.Fatal(err)
	}
	p.Relay.Key, _, _ = ed25519.GenerateKey(nil)
	if _, err := p.Pending(); err == nil || !strings.Contains(err.Error(), "did not sign") {
		t.Fatalf("got %v", err)
	}
}

// TestOpenPush opens the test vectors that the relay and the app read too.
func TestOpenPush(t *testing.T) {
	b, err := os.ReadFile("../../relay/internal/pushwire/testdata/blob.json")
	if err != nil {
		t.Fatal(err)
	}
	type vector struct {
		Name      string
		Key, Blob []byte
		Want      Pushed
	}
	var v struct{ Good, Bad []vector }
	if err := json.Unmarshal(b, &v); err != nil || len(v.Good) == 0 {
		t.Fatalf("%d vectors, %v", len(v.Good), err)
	}
	p, err := New()
	if err != nil {
		t.Fatal(err)
	}
	pub, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	open := func(c vector) (Pushed, error) {
		p.NotifyKey = c.Key
		return p.OpenPush(`{"b":"` + base64.StdEncoding.EncodeToString(c.Blob) + `"}`)
	}
	// The vectors name another relay than the one of this phone.
	p.Relay.Key = pub
	for _, c := range v.Good {
		if m, err := open(c); err == nil || m != c.Want {
			t.Errorf("%s, from another relay: %+v %v", c.Name, m, err)
		}
	}
}
