package phone

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// TestAuthText pins the signed text of both versions, as docs/design.md writes it.
func TestAuthText(t *testing.T) {
	const empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	for v, want := range map[int]string{
		1: "agent-sign-phone-v1\nGET\n/v1/requests\n1797465600\nbm9uY2U\n" + empty,
		2: "agent-sign-phone-v2\n0123456789abcdef\nGET\n/v1/requests\n1797465600\nbm9uY2U\n" + empty,
	} {
		if got := string(AuthText(v, "0123456789abcdef", "GET", "/v1/requests", "1797465600", "bm9uY2U", nil)); got != want {
			t.Errorf("v%d: got %q, want %q", v, got, want)
		}
	}
}

// fakeRelay accepts the given auth versions, and records the version of each call.
func fakeRelay(t *testing.T, p *Phone, accept ...int) *[]int {
	t.Helper()
	pub, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	calls := &[]int{}
	hs := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		sig, _ := base64.StdEncoding.DecodeString(r.Header.Get("Agent-Sign-Auth"))
		status, out := 401, `{"error":"unauthorized"}`
		for _, v := range []int{1, 2} {
			sum := sha256.Sum256(AuthText(v, p.Relay.RK(), r.Method, r.URL.Path, r.Header.Get("Agent-Sign-Time"), r.Header.Get("Agent-Sign-Nonce"), body))
			if !ecdsa.VerifyASN1(&p.Transport.PublicKey, sum[:], sig) {
				continue
			}
			*calls = append(*calls, v)
			for _, a := range accept {
				if a == v {
					status, out = 200, `{"requests":[]}`
				}
			}
		}
		w.Header().Set("Agent-Sign-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(key, []byte("agent-sign-relay-v1\n"+r.URL.Path+"\n"+out))))
		w.WriteHeader(status)
		io.WriteString(w, out)
	}))
	t.Cleanup(hs.Close)
	p.Relay = Relay{Name: "fake", URL: hs.URL, Key: pub}
	return calls
}

func TestAuthVersions(t *testing.T) {
	for _, c := range []struct {
		name   string
		accept []int
		auth   int
		calls  []int
	}{
		{"an older relay gets v1 after one v2 try", []int{1}, 1, []int{2, 1, 1}},
		{"a newer relay gets v2 only", []int{1, 2}, 2, []int{2, 2}},
	} {
		t.Run(c.name, func(t *testing.T) {
			p, err := New()
			if err != nil {
				t.Fatal(err)
			}
			calls := fakeRelay(t, p, c.accept...)
			for range 2 {
				if _, err := p.Pending(); err != nil {
					t.Fatal(err)
				}
			}
			if p.Auth != c.auth || len(*calls) != len(c.calls) {
				t.Fatalf("auth %d after calls %v, want %d after %v", p.Auth, *calls, c.auth, c.calls)
			}
			for i, v := range c.calls {
				if (*calls)[i] != v {
					t.Fatalf("calls %v, want %v", *calls, c.calls)
				}
			}
		})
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
		out := fmt.Sprintf(`{"relay":"fake","rk":%q%s}`, p.Relay.RK(), answer(body))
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
		"the same body":  {sum, true},
		"an older relay": {func([]byte) string { return "" }, true},
		"another body":   {func(b []byte) string { return sum(append(b, ' ')) }, false},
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
	fakeRelay(t, p, 1, 2)
	p.Relay.Key, _, _ = ed25519.GenerateKey(nil)
	if _, err := p.Pending(); err == nil || !strings.Contains(err.Error(), "did not sign") {
		t.Fatalf("got %v", err)
	}
}
