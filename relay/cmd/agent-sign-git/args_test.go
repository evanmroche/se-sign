package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestSignArgs(t *testing.T) {
	for _, args := range []string{
		"-Y sign -n git -f key.pub msg",
		"-Y sign -n git -f key.pub -U msg",
		"-q -U -Y sign -O hashalg=sha512 -f key -n git -- msg",
	} {
		ns, file, err := signArgs(strings.Fields(args))
		if err != nil || ns != "git" || file != "msg" {
			t.Errorf("%s: %q %q %v", args, ns, file, err)
		}
	}
	for _, args := range []string{
		"-Y sign -n git -f key",
		"-Y sign -f key -n git",
		"-Y sign -n git -f key -",
		"-Y sign -n git -f key --",
		"-Y sign -n git -f key a b",
		"-Y sign -n git -f key msg -U",
		"-Y sign -n git -f key key",
		"-Y sign -n git -f",
		"-Y sign -f key msg",
		"-Y sign -n git -w lib -f key",
		"-Y sign -n git -fkey msg",
	} {
		if ns, file, err := signArgs(strings.Fields(args)); err == nil {
			t.Errorf("%s: took %q %q", args, ns, file)
		}
	}
}

// Without exactly one file to sign, nothing reaches the agent, above all not the key file.
func TestSignWithoutAFileSendsNothing(t *testing.T) {
	key := filepath.Join(t.TempDir(), "id")
	if err := os.WriteFile(key, []byte("a private key\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := key + "-link"
	if err := os.Symlink(key, link); err != nil {
		t.Fatal(err)
	}
	for _, tail := range [][]string{{}, {"-"}, {link}, {payloadFile(t, "a"), payloadFile(t, "b")}} {
		sock, ch := fakeAgent(t, 6)
		keygen, out := fakeKeygen(t)
		err := run(t, sock, keygen, append([]string{"-Y", "sign", "-n", "file", "-f", key}, tail...)...)
		if ee, ok := err.(*exec.ExitError); !ok || ee.ExitCode() != 1 {
			t.Errorf("%q: exit %v", tail, err)
		}
		select {
		case m := <-ch:
			t.Errorf("%q: the agent got %q", tail, m)
		default:
		}
		if _, err := os.Stat(out); err == nil {
			t.Errorf("%q: ssh-keygen ran", tail)
		}
	}
}

func TestCleanRemoteHelpers(t *testing.T) {
	for in, want := range map[string]string{
		"gcrypt::https://me:tok@github.com/a/b.git": "",
		"hg::https://me:tok@host/r":                 "",
		"https::https://me:tok@github.com/a/b":      "",
		"ext::sh -c https://me:tok@h":               "",
		"git-remote.x+y::me:tok@h":                  "",
		"foo:https://me:tok@host/r":                 "",
		"https:///me:tok@host/r":                    "",
		"https://me:tok@/r":                         "",
		// These hold "::" and are not helpers.
		"ssh://git@[::1]/r":      "ssh://[::1]/r",
		"ssh://git@[::1]:2222/r": "ssh://[::1]:2222/r",
		"git@[::1]:r":            "[::1]:r",
		"file:///srv/git/w.git":  "file:///srv/git/w.git",
	} {
		if got := cleanRemote(in); got != want {
			t.Errorf("cleanRemote(%q) = %q, want %q", in, got, want)
		}
	}
}
