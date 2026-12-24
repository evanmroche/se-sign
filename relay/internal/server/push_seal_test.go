package server

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

var (
	notifyKey = bytes.Repeat([]byte{0x5a}, 32)
	notifyB64 = base64.StdEncoding.EncodeToString(notifyKey)
)

func withAPNs(c *Config) {
	c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "K", TeamID: "T", Topic: "com.example.agentsign"}
}

// notePusher keeps the pushes, and gives err.
type notePusher struct {
	err         error
	sent, clear chan apns.Notification
}

func newNotePusher() *notePusher {
	return &notePusher{sent: make(chan apns.Notification, 9), clear: make(chan apns.Notification, 9)}
}

func (*notePusher) HasKey(string) bool { return true }

func (p *notePusher) Send(ctx context.Context, env, token string, n apns.Notification) error {
	p.sent <- n
	return p.err
}

func (p *notePusher) Clear(ctx context.Context, env, token string, n apns.Notification) error {
	p.clear <- n
	return nil
}

// phoneOnly is a relay with an apns block and one phone that sends no token at the pairing.
func phoneOnly(t *testing.T) (*harness, *signer, *notePusher) {
	h := newHarness(t, withAPNs)
	p := newNotePusher()
	h.s.Push = p
	phone := newSigner(t, "iphone", "login")
	phone.token, phone.env = "", "production"
	h.mustPair(phone)
	return h, phone, p
}

func (h *harness) postToken(d *signer, want int, body string) string {
	h.t.Helper()
	st, b := h.doAs(d, "POST", "/v1/token", []byte(body))
	if st != want {
		h.t.Fatalf("token %s: %d %s, want %d", body, st, b, want)
	}
	return string(b)
}

const oldBody = `{"apns_token":"beef","apns_env":"production"}`

var sealedBody = `{"apns_token":"beef","apns_env":"production","notify_key":"` + notifyB64 + `"}`

// pushOf makes one request for the phone, denies it, and returns its two pushes.
func pushOf(h *harness, d *signer, p *notePusher) (r Request, sent, clr apns.Notification) {
	h.t.Helper()
	ch := asyncSign(h.client(), d.pub("login"), []byte("data"))
	r = h.waitPendingAs(d)
	h.answerAs(d, r.ID, false, "")
	waitResult(h.t, ch)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for i, c := range []chan apns.Notification{p.sent, p.clear} {
		select {
		case n := <-c:
			if i == 0 {
				sent = n
			} else {
				clr = n
			}
		case <-ctx.Done():
			h.t.Fatal("no push")
		}
	}
	return r, sent, clr
}

func openBlob(t *testing.T, blob []byte) (m pushwire.Message) {
	t.Helper()
	block, _ := aes.NewCipher(notifyKey)
	gcm, _ := cipher.NewGCM(block)
	if len(blob) != 156 {
		t.Fatalf("blob of %d bytes", len(blob))
	}
	text, err := gcm.Open(nil, blob[:12], blob[12:], []byte("agent-sign-push-blob-v1"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(text, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

// With a notification key both pushes are sealed. Without one, they have the form that an older
// app reads.
func TestPushForm(t *testing.T) {
	h, phone, p := phoneOnly(t)
	old := func(when string) {
		t.Helper()
		r, sent, clr := pushOf(h, phone, p)
		if sent.Blob != nil || clr.Blob != nil || sent.ID != r.ID || sent.RK != h.s.rk || sent.Expires != r.Expires || clr.ID != r.ID {
			t.Fatalf("%s: %+v %+v", when, sent, clr)
		}
	}
	h.postToken(phone, 200, oldBody)
	old("old app")

	h.postToken(phone, 200, sealedBody)
	r, sent, clr := pushOf(h, phone, p)
	want := pushwire.Message{V: 1, Op: "new", RID: r.ID, RK: h.s.rk, Exp: r.Expires}
	if m := openBlob(t, sent.Blob); m != want {
		t.Fatalf("alert %+v, want %+v", m, want)
	}
	want.Op = "end"
	if m := openBlob(t, clr.Blob); m != want {
		t.Fatalf("clear push %+v, want %+v", m, want)
	}

	// The key is in the file, so a restart keeps it.
	ds, err := loadDevices(h.s.pairingPath())
	if err != nil || !bytes.Equal(ds[0].notifyKey, notifyKey) {
		t.Fatalf("after a restart: %v", err)
	}
	// The owner put the older app back.
	h.postToken(phone, 200, oldBody)
	old("back to the old app")
}

func TestTokenRefusals(t *testing.T) {
	h, phone, _ := phoneOnly(t)
	h.postToken(phone, 200, sealedBody)
	for _, key := range []string{"AAAA", notifyB64[:43], strings.TrimSuffix(notifyB64, "=") + "A=", "x" + notifyB64, base64.URLEncoding.EncodeToString(bytes.Repeat([]byte{0xff}, 32))} {
		h.postToken(phone, 400, `{"apns_token":"beef","apns_env":"production","notify_key":"`+key+`"}`)
	}
	if !bytes.Equal(h.s.devices[0].notifyKey, notifyKey) {
		t.Fatal("a refused call changed the key")
	}

	// No apns block: the relay refuses the direct choice. An older app sends its token to every
	// relay, so it gets the answer of today.
	h = newHarness(t, nil)
	h.mustPair(phone)
	if b := h.postToken(phone, 409, sealedBody); !strings.Contains(b, "no apns block") {
		t.Fatal(b)
	}
	if h.s.Devices()[0].Push {
		t.Fatal("the relay kept a refused token")
	}
	h.postToken(phone, 200, oldBody)
	h.postToken(phone, 200, `{"apns_token":"","apns_env":"production"}`)
}

func TestPushState(t *testing.T) {
	h, phone, p := phoneOnly(t)
	state := func(want string) {
		t.Helper()
		st, b := h.doAs(phone, "GET", "/v1/status", nil)
		var r struct{ Push json.RawMessage }
		if st != 200 || json.Unmarshal(b, &r) != nil || string(r.Push) != want {
			t.Fatalf("push %s\nwant %s", r.Push, want)
		}
	}
	direct := func(state, err string) string {
		return `{"mode":"direct","topic":"com.example.agentsign","state":"` + state + `","error":"` + err + `"}`
	}
	// The answer to a pairing has it too.
	if _, b := h.pairSigner(phone); !strings.Contains(string(b), `"push":`+direct("no_address", "")) {
		t.Fatalf("pair answer %s", b)
	}
	state(direct("no_address", ""))
	h.postToken(phone, 200, sealedBody)
	state(direct("ok", ""))
	pushOf(h, phone, p)
	state(direct("ok", ""))
	h.notePush("iphone", errors.New("apns: status 500: InternalServerError"))
	state(direct("failing", "apns: status 500: InternalServerError"))
	h.notePush("iphone", nil)
	state(direct("ok", ""))

	// Apple says that the address is dead. The same address counts again when the app sends it again.
	h.notePush("iphone", fmt.Errorf("apns: status 410: %w", apns.ErrUnregistered))
	state(direct("no_address", "apns: status 410: apns: the device token is not registered"))
	h.postToken(phone, 200, sealedBody)
	state(direct("ok", ""))

	// The older app came back and sent its token. Or an older relay ran in between and removed the
	// key from the file. The app must send the key again, and the relay still pushes.
	h.postToken(phone, 200, oldBody)
	state(direct("no_address", ""))
	if _, sent, _ := pushOf(h, phone, p); sent.Blob != nil {
		t.Fatal("sealed with no key")
	}
	h.postToken(phone, 200, sealedBody)

	// One of two keys did not load. Only the phones of its environment have no banners.
	const noKey = "the relay cannot load its APNs key. Run agent-sign health on it"
	key := &apns.Client{}
	for env, one := range map[string]apns.ByEnv{"production": {Production: key}, "development": {Development: key}} {
		for _, e := range []string{"production", "development"} {
			h.s.Push = one
			h.postToken(phone, 200, strings.Replace(sealedBody, "production", e, 1))
			if e == env {
				state(direct("ok", ""))
			} else {
				state(direct("failing", noKey))
			}
		}
	}

	// The path of a key that does not load stays on the relay.
	h.s.Push, h.s.PushProblem = nil, "push is off: cannot load the APNs key: open /private/apns.p8: no such file"
	state(direct("failing", noKey))

	h = newHarness(t, nil)
	h.mustPair(phone)
	state(`{"mode":"off","state":"off","error":""}`)
}

func TestAppReport(t *testing.T) {
	h, phone, _ := phoneOnly(t)
	device := func() string {
		t.Helper()
		_, b := h.doAs(phone, "GET", "/v1/status", nil)
		var r struct{ Devices []json.RawMessage }
		if json.Unmarshal(b, &r) != nil || len(r.Devices) != 1 {
			t.Fatalf("status %s", b)
		}
		_, after, _ := strings.Cut(string(r.Devices[0]), `"seen":`)
		_, after, _ = strings.Cut(after, ",") // the time
		return after
	}
	post := func(app string) {
		t.Helper()
		h.postToken(phone, 200, strings.TrimSuffix(sealedBody, "}")+`,"app":`+app+"}")
	}
	if got := device(); got != "" {
		t.Fatalf("no report: %s", got)
	}
	post(`{"channel":"testflight","build":"1234.0","ends":1797465600}`)
	const want = `"channel":"testflight","build":"1234.0","ends":1797465600}`
	if got := device(); got != want {
		t.Fatalf("got %s", got)
	}
	// A call with no report changes nothing. A bad report does not cost the owner the banners.
	for _, bad := range []string{
		`{"channel":"other","build":"1.0","ends":1}`, `{"channel":"xcode","build":"","ends":1}`, `{"channel":"xcode","build":"0.1","ends":1}`,
		`{"channel":"xcode","build":"1.0\n","ends":1}`, `{"channel":"xcode","build":"1234567890.0","ends":1}`,
		`{"channel":"xcode","build":"1.12345","ends":1}`, `{"channel":"xcode","build":"1.0","ends":-1}`, `{}`, `null`,
		// A wrong type.
		`{"channel":"testflight","build":1234,"ends":1}`, `{"channel":"xcode","build":"1.0","ends":1.5}`, `"x"`, `[]`,
	} {
		h.postToken(phone, 200, oldBody)
		post(bad)
		if got := device(); got != want {
			t.Errorf("%s: %s", bad, got)
		}
		if d := h.s.devices[0]; d.APNsToken != "beef" || !bytes.Equal(d.notifyKey, notifyKey) {
			t.Errorf("%s stopped the rest of the call", bad)
		}
	}
	for _, line := range []string{"unknown channel", "wrong type"} {
		if !strings.Contains(h.logs.String(), line) {
			t.Errorf("no log line with %q", line)
		}
	}
	// The App Store build has no end, and a build from Xcode can lack the second number.
	post(`{"channel":"appstore","build":"1234.12","ends":0}`)
	post(`{"channel":"xcode","build":"1","ends":1797465600}`)
	if ds, err := loadDevices(h.s.pairingPath()); err != nil || *ds[0].App != (AppReport{"xcode", "1", 1797465600}) {
		t.Fatalf("the file: %v", err)
	}
}

func TestPushProblems(t *testing.T) {
	h, phone, _ := phoneOnly(t)
	// The desk has no banners, and that is no problem.
	desk := newSigner(t, "desk", "yk-git")
	desk.token = ""
	h.mustPair(desk)
	problems := func(want ...string) {
		t.Helper()
		got := h.s.Problems()
		if len(got) != len(want) {
			t.Fatalf("problems %q, want %q", got, want)
		}
		for i := range want {
			if !strings.Contains(got[i], want[i]) {
				t.Fatalf("problems %q, want %q", got, want)
			}
		}
	}
	problems(`no banners for "iphone": the app has not sent its address`)
	h.postToken(phone, 200, `{"apns_token":"","apns_env":"production"}`)
	problems() // the owner wants none
	h.postToken(phone, 200, sealedBody)
	problems()
	h.notePush("iphone", apns.ErrUnregistered)
	problems("Open the app on the device")
	h.postToken(phone, 200, `{"apns_token":"","apns_env":"production"}`)
	problems()

	// A build from Xcode, and a key for production only.
	wrongEnv := errors.New("apns: status 403: BadEnvironmentKeyIdInToken")
	h.postToken(phone, 200, strings.Replace(sealedBody, "production", "development", 1))
	h.notePush("iphone", wrongEnv)
	problems(`"iphone" runs a build from Xcode, and this relay has no sandbox key`)
	h.s.cfg.APNs.Sandbox = &APNsKey{KeyFile: "s.p8", KeyID: "S"}
	problems("BadEnvironmentKeyIdInToken")
	h.s.cfg.APNs.Sandbox = nil
	h.postToken(phone, 200, sealedBody)
	h.notePush("iphone", wrongEnv)
	problems("BadEnvironmentKeyIdInToken")
}

// No output of the relay shows the token or the key.
func TestPushSecretsStayInTheFile(t *testing.T) {
	const token = "feedfacefeedface"
	h, phone, p := phoneOnly(t)
	p.err = errors.New("apns: status 500: InternalServerError")
	h.postToken(phone, 200, strings.Replace(sealedBody, "beef", token, 1))
	pushOf(h, phone, p)
	h.notePush("iphone", p.err)

	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go h.s.ServeControl(l)
	out := h.logs.String()
	for _, cmd := range []string{"devices", "health", "status"} {
		b, _ := json.Marshal(controlCall(t, ctl, cmd))
		out += string(b)
	}
	_, b := h.doAs(phone, "GET", "/v1/status", nil)
	out += string(b)
	for _, secret := range []string{token, notifyB64} {
		if strings.Contains(out, secret) {
			t.Errorf("%s is in:\n%s", secret, out)
		}
	}
	if i, err := os.Stat(h.s.pairingPath()); err != nil || i.Mode().Perm() != 0o600 {
		t.Errorf("pairing.json: %v %v", i.Mode(), err)
	}
}
