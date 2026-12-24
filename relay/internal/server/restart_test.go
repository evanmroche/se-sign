package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/se-sign/relay/internal/apns"
)

// A token that Apple refused stays a known problem after a restart, until a new token comes.
func TestDroppedTokenSurvivesRestart(t *testing.T) {
	h, phone, _ := pickSetup(t)
	h.s.notePush("iphone", fmt.Errorf("apns: status 400: %w", apns.ErrUnregistered))
	before := h.s.Problems()
	h2 := newHarnessDir(t, nil, h.s.stateDir)
	if ps := h2.s.Problems(); len(ps) != 1 || ps[0] != before[0] || !strings.Contains(ps[0], "pair the device again") {
		t.Fatalf("problems after a restart: %q, before: %q", ps, before)
	}
	if i := h2.s.Devices()[0]; i.Push || i.PushOK == nil || *i.PushOK || i.PushAt == 0 || i.PushError == "" {
		t.Fatalf("device after a restart: %+v", i)
	}
	// A keys change keeps the problem. A new token ends it, also in the file.
	if st, _ := h2.updateKeys(phone); st != 200 {
		t.Fatal("keys")
	}
	if len(h2.s.Problems()) != 1 {
		t.Fatal("a keys change hid the problem")
	}
	if st, _ := h2.doAs(phone, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatal("token")
	}
	if ds, err := loadDevices(h2.s.pairingPath()); err != nil || ds[0].PushOff != nil {
		t.Fatalf("the file keeps the old failure: %v", err)
	}
	if ps := newHarnessDir(t, nil, h.s.stateDir).s.Problems(); len(ps) != 0 {
		t.Fatalf("problems after a new token and a restart: %q", ps)
	}
}

// A new pairing ends the problem too, and a device that never had a token has none.
func TestDroppedTokenAndPairing(t *testing.T) {
	h, phone, _ := pickSetup(t)
	desk := newSigner(t, "quiet", "k3")
	desk.token = ""
	h.mustPair(desk)
	h.s.notePush("iphone", apns.ErrUnregistered)
	h.mustPair(phone)
	if ps := newHarnessDir(t, nil, h.s.stateDir).s.Problems(); len(ps) != 0 {
		t.Fatalf("problems: %q", ps)
	}
}

// A file from an older relay has no relay name. The first start stores it, so that a
// later rename is noticed.
func TestRenameAfterOldFile(t *testing.T) {
	h, _, _ := pickSetup(t)
	path := h.s.pairingPath()
	b, _ := os.ReadFile(path)
	var f struct {
		Devices []map[string]any `json:"devices"`
	}
	if err := json.Unmarshal(b, &f); err != nil {
		t.Fatal(err)
	}
	for _, d := range f.Devices {
		delete(d, "relay")
	}
	b, _ = json.Marshal(f)
	if err := os.WriteFile(path, b, 0o600); err != nil {
		t.Fatal(err)
	}
	if ps := newHarnessDir(t, nil, h.s.stateDir).s.Problems(); len(ps) != 0 {
		t.Fatalf("first start: %q", ps)
	}
	first, _ := os.Stat(path)
	rename := func(c *Config) { c.Name = "new-name" }
	if ps := newHarnessDir(t, rename, h.s.stateDir).s.Problems(); len(ps) != 2 || !strings.Contains(ps[0], `"test-relay"`) {
		t.Fatalf("after the rename: %q", ps)
	}
	// Only the first start writes the file.
	if second, _ := os.Stat(path); !os.SameFile(first, second) {
		t.Fatal("a later start wrote pairing.json")
	}
}

// The sweeper saves a failed unpair. The owner's second command then succeeds as well.
func TestSweeperSavesUnpair(t *testing.T) {
	h, _, _ := pickSetup(t)
	fix := breakSaves(t, h)
	if err := h.s.UnpairDevice("desk"); err == nil {
		t.Fatal("unpair reported success")
	}
	fix()
	h.s.sweepEvery = 5 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { h.s.RunSweeper(ctx); close(done) }()
	for end := time.Now().Add(3 * time.Second); len(h.s.Problems()) != 0; time.Sleep(5 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("the sweeper did not save")
		}
	}
	cancel()
	<-done
	if got := savedNames(t, h); got != "iphone" {
		t.Fatalf("file: %s", got)
	}
	if err := h.s.UnpairDevice("desk"); err != nil {
		t.Fatalf("second unpair: %v", err)
	}
	if err := h.s.UnpairDevice("desk"); err == nil {
		t.Fatal("a third unpair found the device")
	}
}

// When only the sync of the directory fails, the change is in place and counts.
func TestDirSyncErrorCounts(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root can read every directory")
	}
	h, _, desk := pickSetup(t)
	// Without the read bit, files can change, but the directory cannot be opened to sync it.
	if err := os.Chmod(h.s.stateDir, 0o300); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(h.s.stateDir, 0o700) })
	if err := saveDevices(filepath.Join(h.s.stateDir, "x.json"), h.s.devices); !errors.Is(err, errNotSynced) {
		t.Fatalf("save: %v", err)
	}
	if st, b := h.doAs(desk, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"production"}`)); st != 200 {
		t.Fatalf("token: %d %s", st, b)
	}
	if err := h.s.UnpairDevice("iphone"); err != nil {
		t.Fatalf("unpair: %v", err)
	}
	if got := savedNames(t, h); got != "desk" || len(h.s.Problems()) != 0 {
		t.Fatalf("file: %s, problems: %q", got, h.s.Problems())
	}
	if !strings.Contains(h.logs.String(), "a power loss may undo it") {
		t.Fatal("no log line")
	}
}

// The clock window is 120 seconds on both sides.
func TestClockWindow(t *testing.T) {
	h, phone, _ := pickSetup(t)
	base := time.Now()
	h.s.Now = func() time.Time { return base }
	for off, want := range map[int64]int{-121: 401, -120: 200, 120: 200, 121: 401} {
		hd := h.headers("GET", "/v1/requests", nil, authOpts{key: phone.transport, time: base.Unix() + off})
		if st, _ := h.raw("GET", "/v1/requests", nil, hd); st != want {
			t.Errorf("%d seconds: %d, want %d", off, st, want)
		}
	}
}
