package server

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/evanmroche/se-sign/relay/internal/apns"
)

// breakSaves makes every save of pairing.json fail, as a full disk does, until the
// returned function runs. A folder with a file in it cannot be replaced by a rename.
func breakSaves(t *testing.T, h *harness) func() {
	t.Helper()
	p := h.s.pairingPath()
	if err := os.Rename(p, p+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(p, "x"), 0o700); err != nil {
		t.Fatal(err)
	}
	return func() {
		os.RemoveAll(p)
		if err := os.Rename(p+".old", p); err != nil {
			t.Fatal(err)
		}
	}
}

func savedNames(t *testing.T, h *harness) string {
	t.Helper()
	ds, err := loadDevices(h.s.pairingPath())
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, d := range ds {
		out = append(out, d.Device)
	}
	return strings.Join(out, ",")
}

// A lost device must lose its access even when the disk refuses the save.
func TestUnpairWhenTheSaveFails(t *testing.T) {
	h, phone, desk := pickSetup(t)
	fix := breakSaves(t, h)
	if err := h.s.UnpairDevice("desk"); err == nil || !strings.Contains(err.Error(), "blocked now") {
		t.Fatalf("unpair: %v", err)
	}
	if st, _ := h.doAs(desk, "GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("the removed device: %d", st)
	}
	if ps := h.s.Problems(); len(ps) != 1 || !strings.Contains(ps[0], "pairing.json") {
		t.Fatalf("problems: %q", ps)
	}
	if err := h.s.UnpairDevice("nobody"); err == nil || strings.Contains(err.Error(), "blocked") {
		t.Fatalf("unknown name: %v", err)
	}
	fix()
	if got := savedNames(t, h); got != "iphone,desk" {
		t.Fatalf("file before the retry: %s", got)
	}
	// The same command again saves the change.
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatalf("second unpair: %v", err)
	}
	if got := savedNames(t, h); got != "iphone" || len(h.s.Problems()) != 0 {
		t.Fatalf("file after the retry: %s", got)
	}
	if err := h.s.UnpairDevice("desk"); err == nil {
		t.Fatal("a third unpair found the device")
	}

	// The sweeper repeats a failed save too. Unpair with no name works the same way.
	fix = breakSaves(t, h)
	if err := h.s.Unpair(); err == nil {
		t.Fatal("unpair reported success")
	}
	if st, _ := h.doAs(phone, "GET", "/v1/requests", nil); st != 401 {
		t.Fatalf("after unpair: %d", st)
	}
	fix()
	h.s.retrySave()
	if _, err := os.Stat(h.s.pairingPath()); !os.IsNotExist(err) {
		t.Fatal("the sweeper did not save")
	}
}

// Pairing, token, and keys save first. A failed save changes nothing.
func TestFailedSaveChangesNothing(t *testing.T) {
	h, _, desk := pickSetup(t)
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
		t.Fatal("report")
	}
	fix := breakSaves(t, h)
	if st, _ := h.doAs(desk, "POST", "/v1/token", []byte(`{"apns_token":"aa","apns_env":"production"}`)); st != 500 {
		t.Fatalf("token: %d", st)
	}
	if n, _ := h.pickName("yk-git,git"); n != "yk-git" {
		t.Fatal("a failed token save lost the presence report")
	}
	if st, _ := h.updateKeys(desk); st != 500 {
		t.Fatalf("keys: %d", st)
	}
	if st, _ := h.pairSigner(newSigner(t, "third", "k3")); st != 500 {
		t.Fatalf("pair: %d", st)
	}
	fix()
	if len(h.s.Problems()) != 0 || h.s.devices[1].APNsToken != "abcd" || len(h.s.devices) != 2 {
		t.Fatal("a failed save changed the state")
	}
}

func TestLostRelayKey(t *testing.T) {
	h, _, _ := pickSetup(t)
	key := filepath.Join(h.s.stateDir, "relay.key")
	os.Remove(key)
	_, err := New(h.s.cfg, h.s.stateDir, log.New(io.Discard, "", 0))
	if err == nil || !strings.Contains(err.Error(), key) || !strings.Contains(err.Error(), h.s.pairingPath()) {
		t.Fatalf("start without relay.key: %v", err)
	}
	if _, err := os.Stat(key); !os.IsNotExist(err) {
		t.Fatal("the refused start made a new key")
	}
	// With no paired device, a new key is right.
	os.Remove(h.s.pairingPath())
	if _, err := New(h.s.cfg, h.s.stateDir, log.New(io.Discard, "", 0)); err != nil {
		t.Fatal(err)
	}
}

func TestRelayKeyFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "relay.key")
	k, err := LoadOrCreateKey(path)
	if err != nil {
		t.Fatal(err)
	}
	if again, err := LoadOrCreateKey(path); err != nil || !again.Equal(k) {
		t.Fatalf("second load: %v", err)
	}
	if fi, _ := os.Stat(path); fi.Mode().Perm() != 0o600 || fi.Size() != 32 {
		t.Fatalf("relay.key: %v %d", fi.Mode(), fi.Size())
	}
	if es, _ := os.ReadDir(dir); len(es) != 1 {
		t.Fatalf("files left: %v", es)
	}
	for _, n := range []int{0, 31, 33} {
		os.WriteFile(path, make([]byte, n), 0o600)
		if _, err := LoadOrCreateKey(path); err == nil || !strings.Contains(err.Error(), path) {
			t.Errorf("%d bytes: %v", n, err)
		}
		if b, _ := os.ReadFile(path); len(b) != n {
			t.Errorf("%d bytes: the file changed", n)
		}
	}
}

func TestSyncDir(t *testing.T) {
	if err := syncDir(t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if err := syncDir("/no/such/folder"); !errors.Is(err, errNotSynced) {
		t.Fatalf("got %v", err)
	}
}

func TestConfigWarnings(t *testing.T) {
	good := Config{Name: "vm-1", URL: "https://s.example.com:8443/", Listen: "x", NtfyURL: "https://ntfy.sh/t"}
	if w := good.Warnings(); len(w) != 0 {
		t.Fatalf("good config: %q", w)
	}
	for _, c := range []struct {
		mod  func(*Config)
		want string
		pair bool // the pairing link would not work
	}{
		{func(c *Config) { c.Name = "Build_VM.local" }, "name", true},
		{func(c *Config) { c.URL = "http://s.example.com" }, "url", true},
		{func(c *Config) { c.URL = "https://s.example.com/sesign" }, "url", true},
		{func(c *Config) { c.URL = "https://s.example.com?q=1" }, "url", true},
		{func(c *Config) { c.NtfyURL = "secret-topic" }, "ntfy_url", false},
	} {
		cfg := good
		c.mod(&cfg)
		if err := cfg.Check(); err != nil {
			t.Errorf("%s: a running relay would stop: %v", c.want, err)
		}
		if w := cfg.Warnings(); len(w) != 1 || !strings.HasPrefix(w[0], c.want) || strings.Contains(w[0], "secret") {
			t.Errorf("%s: %q", c.want, w)
		}
		cfg2 := cfg
		cfg2.Listen = "127.0.0.1:0"
		s, err := New(cfg2, t.TempDir(), log.New(io.Discard, "", 0))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.NewPairLink(); (err != nil) != c.pair {
			t.Errorf("%s: pair: %v", c.want, err)
		}
		if ps := s.Problems(); len(ps) != 1 {
			t.Errorf("%s: problems %q", c.want, ps)
		}
	}
}

func TestPushHealth(t *testing.T) {
	h, _, _ := pickSetup(t)
	var mu sync.Mutex
	notes := 0
	h.s.Notify = func(string) { mu.Lock(); notes++; mu.Unlock() }
	info := func() DeviceInfo { return h.s.Devices()[0] }
	if i := info(); i.PushOK != nil || i.PushAt != 0 || len(h.s.Problems()) != 0 {
		t.Fatalf("before any push: %+v", i)
	}
	h.s.notePush("iphone", nil)
	if i := info(); i.PushOK == nil || !*i.PushOK || i.PushAt == 0 || i.PushError != "" {
		t.Fatalf("after a push: %+v", i)
	}
	// The error of an HTTP client holds the device token.
	h.s.notePush("iphone", &url.Error{Op: "Post", URL: "https://api.push.apple.com/3/device/abcd", Err: errors.New("no\nroute")})
	if i := info(); *i.PushOK || i.PushError != "no route" || !i.Push {
		t.Fatalf("after a failure: %+v", i)
	}
	if ps := h.s.Problems(); len(ps) != 1 || !strings.Contains(ps[0], `"iphone" failed`) {
		t.Fatalf("problems: %q", ps)
	}
	h.s.notePush("iphone", context.Canceled)
	h.s.notePush("nobody", errors.New("x"))
	for i := 0; i < 5; i++ {
		h.s.notePush("iphone", errors.New("status 500"))
	}
	h.s.notePush("iphone", nil)
	if len(h.s.Problems()) != 0 {
		t.Fatal("a success did not clear the problem")
	}
	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	if notes != 1 {
		t.Fatalf("%d alerts for one row of failures", notes)
	}
	mu.Unlock()
}

func TestPushUnregisteredDropsTheToken(t *testing.T) {
	h, phone, _ := pickSetup(t)
	notes := make(chan string, 4)
	h.s.Notify = func(m string) { notes <- m }
	dead := fmt.Errorf("apns: status 410: %w", apns.ErrUnregistered)
	h.s.notePush("iphone", dead)
	select {
	case <-notes:
	case <-time.After(2 * time.Second):
		t.Fatal("no alert for a dropped token")
	}
	i := h.s.Devices()[0]
	if i.Push || i.PushOK == nil || *i.PushOK || i.PushError == "" {
		t.Fatalf("device: %+v", i)
	}
	ds, _ := loadDevices(h.s.pairingPath())
	if ds[0].APNsToken != "" || ds[1].APNsToken != "abcd" {
		t.Fatal("the saved tokens are wrong")
	}
	if ps := h.s.Problems(); len(ps) != 1 || !strings.Contains(ps[0], "is off") {
		t.Fatalf("problems: %q", ps)
	}
	if !strings.Contains(h.logs.String(), `push off for device="iphone"`) {
		t.Fatal("no log line")
	}
	h.pendingAs(phone)
	// A new token turns push on again.
	if st, _ := h.doAs(phone, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatal("token")
	}
	if i := h.s.Devices()[0]; !i.Push || i.PushOK != nil || len(h.s.Problems()) != 0 {
		t.Fatalf("after a new token: %+v", i)
	}
}

func TestControlHealth(t *testing.T) {
	h, _, _ := pickSetup(t)
	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go h.s.ServeControl(l)
	if r := controlCall(t, ctl, "health"); !r.OK || r.Problems == nil || len(*r.Problems) != 0 {
		t.Fatalf("healthy: %+v", r)
	}
	h.s.notePush("iphone", errors.New("status 403"))
	if r := controlCall(t, ctl, "health"); !r.OK || r.Problems == nil || len(*r.Problems) != 1 {
		t.Fatalf("with a problem: %+v", r)
	}
	if r := controlCall(t, ctl, "devices"); (*r.Devices)[0].PushError != "status 403" {
		t.Fatalf("devices: %+v", r)
	}
}

// flakyListener fails a few times before it accepts.
type flakyListener struct {
	net.Listener
	fails int
}

func (l *flakyListener) Accept() (net.Conn, error) {
	if l.fails > 0 {
		l.fails--
		return nil, &net.OpError{Op: "accept", Err: syscall.EMFILE}
	}
	return l.Listener.Accept()
}

func TestControlSurvivesAcceptErrors(t *testing.T) {
	h := newHarness(t, nil)
	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- h.s.ServeControl(&flakyListener{l, 3}) }()
	if r := controlCall(t, ctl, "status"); !r.OK {
		t.Fatalf("status: %+v", r)
	}
	l.Close()
	if err := <-done; !errors.Is(err, net.ErrClosed) {
		t.Fatalf("got %v", err)
	}
}

func TestLimitListener(t *testing.T) {
	h := newHarness(t, nil)
	tl, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tl.Close()
	l := h.s.LimitListener(tl).(*limitListener)
	for _, c := range []struct {
		name  string
		allow []net.IP
		max   int
	}{
		{"any source", nil, maxHTTPConnsSource},
		{"a refused source", []net.IP{net.ParseIP("10.0.0.2")}, maxHTTPConnsRefused},
	} {
		h.s.allow = c.allow
		var open []net.Conn
		for i := 0; i < c.max; i++ {
			d, err := net.Dial("tcp", tl.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			a, err := l.Accept()
			if err != nil {
				t.Fatal(err)
			}
			open = append(open, a)
		}
		next := make(chan net.Conn, 1)
		go func() {
			if a, err := l.Accept(); err == nil {
				next <- a
			}
		}()
		extra, err := net.Dial("tcp", tl.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		if !closedByRelay(extra) {
			t.Fatalf("%s: one over the limit was not closed", c.name)
		}
		// A closed connection frees its place, once.
		open[0].Close()
		open[0].Close()
		again, err := net.Dial("tcp", tl.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		defer again.Close()
		select {
		case a := <-next:
			open[0] = a
		case <-time.After(2 * time.Second):
			t.Fatalf("%s: no place after a close", c.name)
		}
		for _, a := range open {
			a.Close()
		}
		if l.total != 0 || l.refused != 0 || len(l.open) != 0 {
			t.Fatalf("%s: counts %d %d %v", c.name, l.total, l.refused, l.open)
		}
	}
}
