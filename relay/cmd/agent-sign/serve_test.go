package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/server"
)

// TestMain lets a test start this binary as the real command.
func TestMain(m *testing.M) {
	if os.Getenv("AGENT_SIGN_TEST_MAIN") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

type relayProc struct {
	t               *testing.T
	cfg, state, run string
}

func (r *relayProc) command(args ...string) *exec.Cmd {
	c := exec.Command(os.Args[0], args...)
	c.Env = append(os.Environ(), "AGENT_SIGN_TEST_MAIN=1", "PATH=/nonexistent")
	return c
}

func (r *relayProc) serveArgs(state, run string) []string {
	return []string{"serve", "-config", r.cfg, "-state", state, "-run", run, "-agent-mode", "0660",
		"-update-state", filepath.Join(filepath.Dir(r.cfg), "status.json")}
}

// start runs the daemon and waits until it answers.
func (r *relayProc) start() (*exec.Cmd, *bytes.Buffer) {
	r.t.Helper()
	c := r.command(r.serveArgs(r.state, r.run)...)
	var log bytes.Buffer
	c.Stderr = &log
	if err := c.Start(); err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { c.Process.Kill(); c.Wait() })
	for i := 0; i < 500; i++ {
		if out, err := r.command("status", "-run", r.run).Output(); err == nil {
			if string(out) != "pending 0\nversion dev+dev\nupdates off\n" {
				r.t.Fatalf("status: %q", out)
			}
			return c, &log
		}
		time.Sleep(10 * time.Millisecond)
	}
	r.t.Fatal("the daemon does not answer")
	return nil, nil
}

func mode(t *testing.T, path string) os.FileMode {
	t.Helper()
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return fi.Mode().Perm()
}

// newRelayProc returns a relay with its own folders, a free address, and a function that
// writes the config.
func newRelayProc(t *testing.T) (r *relayProc, addr string, conf func(listen, more string)) {
	t.Helper()
	// A short path: macOS limits a socket path to 104 bytes.
	dir, err := os.MkdirTemp("/tmp", "ses")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr = l.Addr().String()
	l.Close()
	r = &relayProc{t: t, cfg: filepath.Join(dir, "config.json"), state: filepath.Join(dir, "state"), run: filepath.Join(dir, "run")}
	conf = func(listen, more string) {
		body := fmt.Sprintf(`{"name":"vm","url":"https://s.example.com","listen":%q%s}`, listen, more)
		if err := os.WriteFile(r.cfg, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return r, addr, conf
}

func TestServeProcess(t *testing.T) {
	r, addr, conf := newRelayProc(t)
	dir := filepath.Dir(r.cfg)
	conf(addr, "")
	first, _ := r.start()

	for name, want := range map[string]os.FileMode{
		"run/agent.sock": 0o660, "run/control.sock": 0o600, "state/relay.key": 0o600, "state": 0o700, "run": 0o700,
		"state/state.lock": 0o600, "run/run.lock": 0o600,
	} {
		if got := mode(t, filepath.Join(dir, name)); got != want {
			t.Errorf("%s: mode %o, want %o", name, got, want)
		}
	}
	key, _ := os.ReadFile(filepath.Join(r.state, "relay.key"))
	if out, err := r.command("pair", "-run", r.run).Output(); err != nil || !strings.HasPrefix(string(out), "agentsign://pair?") {
		t.Fatalf("pair: %v %q", err, out)
	} else {
		// The owner compares the rk with the one that the app makes from the key in the link.
		link, err := url.Parse(strings.Fields(string(out))[0])
		if err != nil {
			t.Fatal(err)
		}
		pub, _ := base64.RawURLEncoding.DecodeString(link.Query().Get("key"))
		sum := sha256.Sum256(pub)
		if want := fmt.Sprintf("Relay ID (rk): %x\n", sum[:8]); !strings.Contains(string(out), want) {
			t.Fatalf("pair: no %q in %q", want, out)
		}
	}
	if out, err := r.command("health", "-run", r.run).Output(); err != nil || string(out) != "ok\n" {
		t.Fatalf("health: %v %q", err, out)
	}

	// The updater's state shows after the line that install.sh reads.
	os.WriteFile(filepath.Join(dir, "status.json"), []byte(`{"mode":"on","state":"failed","target":"abc","error":"no Go"}`), 0o644)
	if out, err := r.command("status", "-run", r.run).Output(); err != nil || string(out) != "pending 0\nversion dev+dev\nupdates on, failed abc: no Go\n" {
		t.Fatalf("status with an updater: %v %q", err, out)
	}
	os.Remove(filepath.Join(dir, "status.json"))

	// A second daemon must refuse, and leave the first one's sockets alone: with the same
	// folders, with one of them, and with only the port in common.
	other := filepath.Join(dir, "other")
	for _, c := range []struct{ state, run, want string }{
		{r.state, r.run, "another agent-sign is running"},
		{r.state, other, "another agent-sign is running"},
		{other, r.run, "another agent-sign is running"},
		{other, other, "address already in use"},
	} {
		out, err := r.command(r.serveArgs(c.state, c.run)...).CombinedOutput()
		if err == nil || !strings.Contains(string(out), c.want) {
			t.Fatalf("second serve on %s %s: %v %s", c.state, c.run, err, out)
		}
		if out, err := r.command("status", "-run", r.run).CombinedOutput(); err != nil {
			t.Fatalf("the first daemon is cut off: %v %s", err, out)
		}
		if c, err := net.Dial("unix", filepath.Join(r.run, "agent.sock")); err != nil {
			t.Fatalf("agent socket: %v", err)
		} else {
			c.Close()
		}
	}

	// SIGTERM is a clean stop. A restart keeps the key.
	first.Process.Signal(syscall.SIGTERM)
	if err := first.Wait(); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if out, err := r.command("health", "-run", r.run).CombinedOutput(); err == nil {
		t.Fatalf("health with no daemon: %s", out)
	}
	conf(addr, `,"apns":{"key_file":"/no/such/key","key_id":"a","team_id":"b","topic":"c"}`)
	second, _ := r.start()
	if again, _ := os.ReadFile(filepath.Join(r.state, "relay.key")); !bytes.Equal(key, again) {
		t.Fatal("the restart changed the key")
	}
	// The APNs key does not load: the relay runs, and health says so.
	out, err := r.command("health", "-run", r.run).Output()
	if err == nil || !strings.HasPrefix(string(out), "push is off") || strings.Count(string(out), "\n") != 1 {
		t.Fatalf("health without the APNs key: %v %q", err, out)
	}
	// After a crash the lock is free.
	second.Process.Kill()
	second.Wait()
	r.start()
}

func TestPrintDevicesPushError(t *testing.T) {
	no := false
	var b strings.Builder
	printDevices(&b, []server.DeviceInfo{{Device: "phone", Push: true, PushOK: &no, PushAt: 1797451200, PushError: "status 403"}})
	if !strings.Contains(b.String(), `The last push to "phone" failed at 2026-12-16 20:00Z: status 403`) {
		t.Fatalf("output:\n%s", b.String())
	}
}

// The kernel says only "invalid argument" for a socket path that is too long.
func TestServeLongSocketPath(t *testing.T) {
	r, addr, conf := newRelayProc(t)
	conf(addr, "")
	r.run = filepath.Join(filepath.Dir(r.cfg), strings.Repeat("r", maxSockPath))
	for _, args := range [][]string{r.serveArgs(r.state, r.run), {"status", "-run", r.run}} {
		if out, err := r.command(args...).CombinedOutput(); err == nil || !strings.Contains(string(out), "is too long") {
			t.Errorf("%s: %v %s", args[0], err, out)
		}
	}
	// The longest path that works.
	r.run = r.run[:maxSockPath-len("/control.sock")]
	r.start()
}
