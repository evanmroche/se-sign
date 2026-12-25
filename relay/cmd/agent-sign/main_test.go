package main

import (
	"strings"
	"testing"

	"github.com/evanmroche/agent-sign/relay/internal/server"
)

func TestParseAgentMode(t *testing.T) {
	for in, want := range map[string]uint32{"0600": 0o600, "600": 0o600, "0660": 0o660, "660": 0o660} {
		got, err := parseAgentMode(in)
		if err != nil || uint32(got) != want {
			t.Errorf("%s: got %o %v", in, got, err)
		}
	}
	for _, in := range []string{"0666", "0777", "", "rw"} {
		if _, err := parseAgentMode(in); err == nil {
			t.Errorf("%q accepted", in)
		}
	}
}

func TestDefaultPaths(t *testing.T) {
	cfg, state, run := defaultPaths()
	if cfg == "" || state == "" || !strings.HasPrefix(run, "/") {
		t.Fatalf("defaults %q %q %q", cfg, state, run)
	}
	// macOS refuses a Unix socket path of 104 bytes or more.
	if n := len(run + "/control.sock"); n >= 104 {
		t.Fatalf("socket path is %d bytes", n)
	}
}

func TestFullVersion(t *testing.T) {
	defer func(v, c string) { version, commit = v, c }(version, commit)
	if got := fullVersion(); got != "dev+dev" {
		t.Errorf("no flags: %q", got)
	}
	version, commit = "1.4.0", "0123456789abcdef0123456789abcdef01234567"
	if got := fullVersion(); got != "1.4.0+0123456789abcdef0123456789abcdef01234567" {
		t.Errorf("a release: %q", got)
	}
}

func TestControlLine(t *testing.T) {
	for _, c := range []struct {
		cmd  string
		args []string
		want string
	}{
		{"pair", nil, "pair"},
		{"unpair", nil, "unpair"},
		{"unpair", []string{"16 Pro"}, "unpair 16 Pro"},
		{"devices", nil, "devices"},
		{"health", nil, "health"},
	} {
		if got, err := controlLine(c.cmd, c.args); err != nil || got != c.want {
			t.Errorf("%s %v: %q %v", c.cmd, c.args, got, err)
		}
	}
	for _, c := range []struct {
		cmd  string
		args []string
	}{
		{"pair", []string{"x"}},
		{"devices", []string{"x"}},
		{"unpair", []string{"a", "b"}},
		{"unpair", []string{""}},
		{"unpair", []string{"a\nb"}},
	} {
		if _, err := controlLine(c.cmd, c.args); err == nil {
			t.Errorf("%s %v accepted", c.cmd, c.args)
		}
	}
}

func TestPrintDevices(t *testing.T) {
	var b strings.Builder
	printDevices(&b, nil)
	if !strings.Contains(b.String(), "No devices") {
		t.Fatalf("empty: %q", b.String())
	}
	b.Reset()
	printDevices(&b, []server.DeviceInfo{
		{Device: "16 Pro", TransportFP: "SHA256:abc", Keys: []string{"git", "login"}, Push: true, Paired: 1797465600, Version: "1.4.0+dev", Seen: 1797465660},
		{Device: "desk", TransportFP: "SHA256:def", Keys: []string{"yk-git"}, Version: "1.4.0+dev", Seen: 1797465720, SeenSaved: true},
	})
	out := b.String()
	for _, want := range []string{"DEVICE", `"16 Pro"`, "git,login", "yes", "1.4.0+dev", "2026-12-17 00:01Z  ", "2026-12-17 00:02Z or later", `"desk"`, "no"} {
		if !strings.Contains(out, want) {
			t.Fatalf("missing %q in\n%s", want, out)
		}
	}
}
