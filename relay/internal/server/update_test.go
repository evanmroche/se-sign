package server

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

const testCommit = "0123456789abcdef0123456789abcdef01234567"

// updaterSetup is pairTwo with an updater whose state file holds text.
func updaterSetup(t *testing.T, text string) (*harness, *signer, *signer) {
	h, phone, desk := pairTwo(t)
	dir := t.TempDir()
	h.s.UpdateState, h.s.UpdateRequest = filepath.Join(dir, "status.json"), filepath.Join(dir, "update-request")
	setState(t, h, text)
	return h, phone, desk
}

func setState(t *testing.T, h *harness, text string) {
	t.Helper()
	if err := os.WriteFile(h.s.UpdateState, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestStatus(t *testing.T) {
	h, phone, desk := updaterSetup(t, `{"mode":"on","state":"building","target":"`+testCommit+`","error":"","checked":1797465600}`)
	h.s.Version, h.s.Commit = "1.4.0", testCommit
	now := time.Now()
	h.s.Now = func() time.Time { return now }
	h.pendingAs(desk)
	st, b := h.doAs(phone, "GET", "/v1/status", nil)
	if st != 200 {
		t.Fatalf("%d %s", st, b)
	}
	// The exact names of the contract.
	var got, want map[string]any
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	wantText, _ := json.Marshal(map[string]any{
		"version": "1.4.0", "commit": testCommit, "os": runtime.GOOS, "started": h.s.started.Unix(), "protocol": 1, "pending": 0,
		"update": map[string]any{"mode": "on", "state": "building", "target": testCommit, "error": "", "checked": 1797465600},
		"devices": []any{
			map[string]any{"device": "iphone", "version": "1.0.0+dev", "seen": now.Unix()},
			map[string]any{"device": "desk", "version": "1.0.0+dev", "seen": now.Unix()},
		},
		"push": map[string]any{"mode": "off", "state": "off", "error": ""},
	})
	json.Unmarshal(wantText, &want)
	a, _ := json.Marshal(got)
	c, _ := json.Marshal(want)
	if string(a) != string(c) {
		t.Fatalf("got\n%s\nwant\n%s", a, c)
	}
	// Only a paired device may ask.
	if st, _ := h.raw("GET", "/v1/status", nil, nil); st != 401 {
		t.Fatalf("unsigned: %d", st)
	}
	if st, _ := h.doAs(phone, "POST", "/v1/status", nil); st != 405 {
		t.Fatalf("POST: %d", st)
	}
}

func TestUpdateInfo(t *testing.T) {
	h, phone, _ := updaterSetup(t, "")
	unreadable := UpdateInfo{Mode: "off", State: "idle", Error: badUpdateState}
	for text, want := range map[string]UpdateInfo{
		`{"mode":"off","state":"idle"}`: {Mode: "off", State: "idle"},
		`{"mode":"on","state":"failed","error":"the build\nfailed","checked":5,"later":1}`: {Mode: "on", State: "failed", Error: "the build failed", Checked: 5},
		`{"mode":"on","state":"failed","error":"` + strings.Repeat("x", 300) + `"}`:        {Mode: "on", State: "failed", Error: strings.Repeat("x", 200) + "..."},
		``:                         unreadable,
		`{"mode":"on","state":"id`: unreadable,
		`{"mode":"on"}`:            unreadable,
		`{"mode":"on","state":"dancing","error":"x"}`:   {Mode: "on", State: "checking", Error: "x"},
		`{"mode":"yes","state":"idle"}`:                 unreadable,
		`{"mode":"local","state":"idle"}`:               unreadable,
		`{"mode":"on","state":"idle","checked":"soon"}`: unreadable,
	} {
		setState(t, h, text)
		if got := h.s.updateInfo(); got != want {
			t.Errorf("%s: %+v, want %+v", text, got, want)
		}
		if st, _ := h.doAs(phone, "GET", "/v1/status", nil); st != 200 {
			t.Errorf("%s: %d", text, st)
		}
	}
	os.Remove(h.s.UpdateState)
	if got := h.s.updateInfo(); got != (UpdateInfo{Mode: "off", State: "idle"}) {
		t.Errorf("no file: %+v", got)
	}
	os.Mkdir(h.s.UpdateState, 0o700)
	if got := h.s.updateInfo(); got != unreadable {
		t.Errorf("a folder: %+v", got)
	}
	h.s.UpdateState = ""
	if got := h.s.updateInfo(); got != (UpdateInfo{Mode: "local", State: "idle"}) {
		t.Errorf("no updater: %+v", got)
	}
}

func TestUpdateStartsTheUpdater(t *testing.T) {
	h, _, desk := updaterSetup(t, `{"mode":"on","state":"idle"}`)
	base := time.Now()
	now := base
	h.s.Now = func() time.Time { return now }
	// ask makes the call, and reports whether the relay wrote the file.
	ask := func(want int) bool {
		t.Helper()
		os.Remove(h.s.UpdateRequest)
		hd := h.headers("POST", "/v1/update", nil, authOpts{key: desk.transport, time: now.Unix()})
		st, b := h.raw("POST", "/v1/update", nil, hd)
		if st != want {
			t.Fatalf("%d %s, want %d", st, b, want)
		}
		var r Status
		if st == 200 && (json.Unmarshal(b, &r) != nil || r.Update.Mode != "on" || r.Protocol != 1) {
			t.Fatalf("answer %s", b)
		}
		_, err := os.Stat(h.s.UpdateRequest)
		return err == nil
	}
	if !ask(200) {
		t.Fatal("the first call did not start the updater")
	}
	if !strings.Contains(h.logs.String(), `update: device="desk" asked for a check`) {
		t.Fatalf("no journal line:\n%s", h.logs.String())
	}
	now = base.Add(updateEvery - time.Second)
	if ask(200) {
		t.Fatal("a second start in 10 minutes")
	}
	if !strings.Contains(h.logs.String(), `update: device="desk" asked again`) {
		t.Fatalf("no journal line:\n%s", h.logs.String())
	}
	now = base.Add(updateEvery)
	if !ask(200) {
		t.Fatal("no start after 10 minutes")
	}
	// A file that the relay cannot write does not use up the limit.
	now = now.Add(updateEvery)
	good := h.s.UpdateRequest
	h.s.UpdateRequest = "/no/such/folder/update-request"
	ask(500)
	h.s.UpdateRequest = good
	if !ask(200) {
		t.Fatal("no start after a failed one")
	}
	// A state that this relay does not know does not turn updates off.
	now = now.Add(updateEvery)
	setState(t, h, `{"mode":"on","state":"rolling_back"}`)
	if !ask(200) {
		t.Fatal("no start with an unknown state")
	}
}

func TestUpdateRefusals(t *testing.T) {
	h, _, desk := updaterSetup(t, `{"mode":"on","state":"idle"}`)
	refused := func(what string, want int, text string, st int, b []byte) {
		t.Helper()
		if st != want || !strings.Contains(string(b), text) {
			t.Errorf("%s: %d %s", what, st, b)
		}
	}
	st, b := h.raw("POST", "/v1/update", nil, nil)
	refused("unsigned", 401, "unauthorized", st, b)
	st, b = h.doAs(desk, "GET", "/v1/update", nil)
	refused("GET", 405, "method", st, b)
	st, b = h.doAs(desk, "POST", "/v1/update", []byte(`{"commit":"`+testCommit+`"}`))
	refused("a body", 400, "must be empty", st, b)
	setState(t, h, `{"mode":"off","state":"idle"}`)
	st, b = h.doAs(desk, "POST", "/v1/update", nil)
	refused("off", 409, "agent-sign-update enable", st, b)
	setState(t, h, `{"mode":"off","state":"failed","error":"the build failed"}`)
	st, b = h.doAs(desk, "POST", "/v1/update", nil)
	refused("off after a failure", 409, "agent-sign-update enable", st, b)
	// A file that the relay cannot use does not say that updates are off.
	setState(t, h, `{"mode":"on","sta`)
	st, b = h.doAs(desk, "POST", "/v1/update", nil)
	refused("a broken file", 500, badUpdateState+". Run on the server: sudo agent-sign-update now", st, b)
	h.s.UpdateState = ""
	st, b = h.doAs(desk, "POST", "/v1/update", nil)
	refused("local", 409, "Desk", st, b)
	if _, err := os.Stat(h.s.UpdateRequest); err == nil {
		t.Fatal("a refused call started the updater")
	}
	if n := strings.Count(h.logs.String(), `update refused: device="desk"`); n != 4 {
		t.Fatalf("%d journal lines", n)
	}
}

func TestControlVersions(t *testing.T) {
	h, phone, _ := updaterSetup(t, `{"mode":"on","state":"idle"}`)
	h.s.Version, h.s.Commit = "1.4.0", testCommit
	h.pendingAs(phone)
	ctl := filepath.Join(shortDir(t), "control.sock")
	l, err := net.Listen("unix", ctl)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go h.s.ServeControl(l)
	if r := controlCall(t, ctl, "status"); !r.OK || *r.Pending != 0 || r.Version != "1.4.0+"+testCommit || r.Update.Mode != "on" {
		t.Fatalf("status: %+v", r)
	}
	if d := (*controlCall(t, ctl, "devices").Devices)[0]; d.Version != "1.0.0+dev" || d.Seen == 0 {
		t.Fatalf("devices: %+v", d)
	}
}

// The desk waits for open requests of any device, also of one that is not itself.
func TestStatusCountsPendingRequests(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	if n := h.s.status(h.s.devices[0]).Pending; n != 0 {
		t.Fatalf("pending %d before a request", n)
	}
	c := h.client()
	done := make(chan struct{})
	go func() { c.Sign(h.loginPub, []byte("data")); close(done) }()
	r := h.waitPending(1)[0]
	if n := h.s.status(h.s.devices[0]).Pending; n != 1 {
		t.Fatalf("pending %d with one open request", n)
	}
	h.answer(r.ID, false, "")
	<-done
	if n := h.s.status(h.s.devices[0]).Pending; n != 0 {
		t.Fatalf("pending %d after the answer", n)
	}
}
