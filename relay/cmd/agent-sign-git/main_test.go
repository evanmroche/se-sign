package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/binary"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// TestMain lets the test binary run as agent-sign-git, so the tests can exec it.
func TestMain(m *testing.M) {
	if os.Getenv("AGENT_SIGN_GIT_AS_MAIN") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

// fakeAgent answers each message with reply and sends what it got on ch.
func fakeAgent(t *testing.T, reply byte) (string, chan []byte) {
	dir, err := os.MkdirTemp("/tmp", "sesg")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "a.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	ch := make(chan []byte, 4)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			var lb [4]byte
			if _, err := io.ReadFull(c, lb[:]); err == nil {
				msg := make([]byte, binary.BigEndian.Uint32(lb[:]))
				io.ReadFull(c, msg)
				ch <- msg
				c.Write([]byte{0, 0, 0, 1, reply})
			}
			c.Close()
		}
	}()
	return sock, ch
}

// fakeKeygen writes a script that records its arguments.
func fakeKeygen(t *testing.T) (string, string) {
	dir := t.TempDir()
	out := filepath.Join(dir, "args")
	script := filepath.Join(dir, "ssh-keygen")
	body := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + out + "\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return script, out
}

func run(t *testing.T, sock, keygen string, args ...string) error {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), "AGENT_SIGN_GIT_AS_MAIN=1", "SSH_AUTH_SOCK="+sock, "AGENT_SIGN_SSH_KEYGEN="+keygen, "AGENT_SIGN_PREFER=")
	// The developer's own git config may set agent-sign.prefer.
	cmd.Env = append(cmd.Env, noGitConfig...)
	// Not in this repo: its remote would reach the agent.
	cmd.Dir = t.TempDir()
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func payloadFile(t *testing.T, data string) string {
	p := filepath.Join(t.TempDir(), "payload")
	if err := os.WriteFile(p, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestSignSendsPayloadThenRunsKeygen(t *testing.T) {
	sock, ch := fakeAgent(t, 6)
	keygen, out := fakeKeygen(t)
	pf := payloadFile(t, "tree abc\n\nmsg\n")
	args := []string{"-Y", "sign", "-n", "git", "-f", "/tmp/key.pub", "-U", pf}
	if err := run(t, sock, keygen, args...); err != nil {
		t.Fatal(err)
	}
	msg := <-ch
	want := []byte{27}
	want = sshwire.AppendString(want, []byte("payload@agent-sign.evanmroche.com"))
	want = sshwire.AppendString(want, []byte("tree abc\n\nmsg\n"))
	if string(msg) != string(want) {
		t.Fatalf("agent got %q", msg)
	}
	got, err := os.ReadFile(out)
	if err != nil {
		t.Fatal("ssh-keygen did not run")
	}
	if strings.TrimSpace(string(got)) != strings.Join(args, "\n") {
		t.Fatalf("ssh-keygen args %q", got)
	}
}

func TestSignRefusedSignsNothing(t *testing.T) {
	sock, _ := fakeAgent(t, 5)
	keygen, out := fakeKeygen(t)
	err := run(t, sock, keygen, "-Y", "sign", "-n", "git", "-f", "k", payloadFile(t, "x"))
	if ee, ok := err.(*exec.ExitError); !ok || ee.ExitCode() != 1 {
		t.Fatalf("exit: %v", err)
	}
	if _, err := os.Stat(out); err == nil {
		t.Fatal("ssh-keygen ran after a refusal")
	}
}

func TestNoAgentSignsNothing(t *testing.T) {
	keygen, out := fakeKeygen(t)
	if err := run(t, "/nonexistent/sock", keygen, "-Y", "sign", "-n", "git", "-f", "k", payloadFile(t, "x")); err == nil {
		t.Fatal("no error without an agent")
	}
	if _, err := os.Stat(out); err == nil {
		t.Fatal("ssh-keygen ran without an agent")
	}
}

func TestVerifyPassesThrough(t *testing.T) {
	sock, ch := fakeAgent(t, 5)
	keygen, out := fakeKeygen(t)
	args := []string{"-Y", "verify", "-n", "git", "-f", "allowed", "-I", "me", "-s", "sig"}
	if err := run(t, sock, keygen, args...); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ch:
		t.Fatal("verify talked to the agent")
	default:
	}
	got, _ := os.ReadFile(out)
	if strings.TrimSpace(string(got)) != strings.Join(args, "\n") {
		t.Fatalf("ssh-keygen args %q", got)
	}
}

// pickAgent answers the payload extension with SUCCESS and the pick extension
// with pickReply (a whole message). It sends each message it got on ch.
func pickAgent(t *testing.T, pickReply []byte) (string, chan []byte) {
	dir, err := os.MkdirTemp("/tmp", "sesg")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "a.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	ch := make(chan []byte, 8)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				for {
					var lb [4]byte
					if _, err := io.ReadFull(c, lb[:]); err != nil {
						return
					}
					msg := make([]byte, binary.BigEndian.Uint32(lb[:]))
					if _, err := io.ReadFull(c, msg); err != nil {
						return
					}
					ch <- msg
					reply := []byte{5}
					r := sshwire.NewReader(msg[1:])
					switch string(r.String()) {
					case extPayload:
						reply = []byte{6}
					case extPick:
						reply = pickReply
					}
					c.Write(append(sshwire.AppendUint32(nil, uint32(len(reply))), reply...))
				}
			}(c)
		}
	}()
	return sock, ch
}

// keyKeygen writes a script that records its arguments, and the contents and
// mode of the file after -f.
func keyKeygen(t *testing.T) (script, argsOut, keyOut string) {
	dir := t.TempDir()
	argsOut = filepath.Join(dir, "args")
	keyOut = filepath.Join(dir, "key")
	script = filepath.Join(dir, "ssh-keygen")
	body := "#!/bin/sh\nprintf '%s\\n' \"$@\" > " + argsOut + "\n" +
		"while [ $# -gt 0 ]; do if [ \"$1\" = -f ]; then cat \"$2\" > " + keyOut + " 2>/dev/null; ls -l \"$2\" 2>/dev/null | cut -c1-10 >> " + keyOut + "; fi; shift; done\n"
	if err := os.WriteFile(script, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	return script, argsOut, keyOut
}

func runEnv(t *testing.T, sock, keygen string, env []string, args ...string) error {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), "AGENT_SIGN_GIT_AS_MAIN=1", "SSH_AUTH_SOCK="+sock, "AGENT_SIGN_SSH_KEYGEN="+keygen)
	cmd.Env = append(cmd.Env, env...)
	// Not in this repo, unless the test names a folder: its remote would reach the agent.
	cmd.Dir = t.TempDir()
	for _, e := range env {
		if d, ok := strings.CutPrefix(e, "TEST_DIR="); ok {
			cmd.Dir = d
		}
	}
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func testKey(t *testing.T) ssh.PublicKey {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	p, _ := ssh.NewPublicKey(&k.PublicKey)
	return p
}

// noGitConfig keeps the test from reading the developer's git config.
var noGitConfig = []string{"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "HOME=/nonexistent"}

func TestPickReplacesKeyFile(t *testing.T) {
	picked := testKey(t)
	reply := sshwire.AppendString([]byte{6}, []byte("yk-git"))
	reply = sshwire.AppendString(reply, picked.Marshal())
	sock, ch := pickAgent(t, reply)
	keygen, argsOut, keyOut := keyKeygen(t)
	orig := filepath.Join(t.TempDir(), "orig.pub")
	os.WriteFile(orig, []byte("ssh-ed25519 AAAA orig\n"), 0o600)
	pf := payloadFile(t, "tree abc\n")
	env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", orig, "-U", pf); err != nil {
		t.Fatal(err)
	}
	// The payload went first, then the pick.
	want := sshwire.AppendString([]byte{27}, []byte(extPayload))
	want = sshwire.AppendString(want, []byte("tree abc\n"))
	if got := <-ch; string(got) != string(want) {
		t.Fatalf("first message %q", got)
	}
	want = sshwire.AppendString([]byte{27}, []byte(extPick))
	want = sshwire.AppendString(want, []byte("yk-git,git"))
	if got := skipSignAny(ch); string(got) != string(want) {
		t.Fatalf("second message %q", got)
	}
	args, _ := os.ReadFile(argsOut)
	lines := strings.Split(strings.TrimSpace(string(args)), "\n")
	if len(lines) != 8 || lines[4] != "-f" || lines[5] == orig || lines[6] != "-U" || lines[7] != pf {
		t.Fatalf("ssh-keygen args %q", lines)
	}
	key, _ := os.ReadFile(keyOut)
	k := strings.Split(strings.TrimSpace(string(key)), "\n")
	wantLine := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(picked))) + " agent-sign-yk-git"
	if len(k) != 2 || k[0] != wantLine || k[1] != "-rw-------" {
		t.Fatalf("key file %q", k)
	}
	// The temp key file is gone.
	if _, err := os.Stat(lines[5]); err == nil {
		t.Fatal("temp key file left behind")
	}
}

func TestPickFromGitConfig(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	picked := testKey(t)
	reply := sshwire.AppendString([]byte{6}, []byte("git"))
	reply = sshwire.AppendString(reply, picked.Marshal())
	sock, ch := pickAgent(t, reply)
	keygen, _, keyOut := keyKeygen(t)
	cfg := filepath.Join(t.TempDir(), "gitconfig")
	os.WriteFile(cfg, []byte("[agent-sign]\n\tprefer = yk-git,git\n"), 0o600)
	env := []string{"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=" + cfg, "HOME=/nonexistent", "AGENT_SIGN_PREFER="}
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "orig", "-U", payloadFile(t, "x")); err != nil {
		t.Fatal(err)
	}
	<-ch
	want := sshwire.AppendString([]byte{27}, []byte(extPick))
	want = sshwire.AppendString(want, []byte("yk-git,git"))
	if got := skipSignAny(ch); string(got) != string(want) {
		t.Fatalf("pick message %q", got)
	}
	key, _ := os.ReadFile(keyOut)
	if !strings.HasPrefix(string(key), strings.TrimSpace(string(ssh.MarshalAuthorizedKey(picked)))) {
		t.Fatalf("key file %q", key)
	}
}

func TestNoPreferenceKeepsKey(t *testing.T) {
	sock, ch := pickAgent(t, []byte{5})
	keygen, argsOut, _ := keyKeygen(t)
	pf := payloadFile(t, "x")
	args := []string{"-Y", "sign", "-n", "git", "-f", "orig", "-U", pf}
	env := append([]string{"AGENT_SIGN_PREFER="}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, args...); err != nil {
		t.Fatal(err)
	}
	<-ch // the payload
	select {
	case m := <-ch:
		t.Fatalf("asked the agent again: %q", m)
	default:
	}
	got, _ := os.ReadFile(argsOut)
	if strings.TrimSpace(string(got)) != strings.Join(args, "\n") {
		t.Fatalf("ssh-keygen args %q", got)
	}
}

func TestPickFailureKeepsKey(t *testing.T) {
	bad := map[string][]byte{
		"failure":   {5},
		"truncated": {6, 0, 0, 0, 9, 'x'},
		"bad blob":  sshwire.AppendString(sshwire.AppendString([]byte{6}, []byte("git")), []byte("junk")),
	}
	for name, reply := range bad {
		t.Run(name, func(t *testing.T) {
			sock, ch := pickAgent(t, reply)
			keygen, argsOut, _ := keyKeygen(t)
			pf := payloadFile(t, "x")
			args := []string{"-Y", "sign", "-n", "git", "-f", "orig", "-U", pf}
			env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
			if err := runEnv(t, sock, keygen, env, args...); err != nil {
				t.Fatal(err)
			}
			if m := <-ch; !strings.Contains(string(m), extPayload) {
				t.Fatalf("payload not sent first: %q", m)
			}
			got, _ := os.ReadFile(argsOut)
			if strings.TrimSpace(string(got)) != strings.Join(args, "\n") {
				t.Fatalf("ssh-keygen args %q", got)
			}
		})
	}
}

func TestVerifyNeverPicks(t *testing.T) {
	sock, ch := pickAgent(t, []byte{5})
	keygen, argsOut, _ := keyKeygen(t)
	args := []string{"-Y", "verify", "-n", "git", "-f", "allowed", "-I", "me", "-s", "sig"}
	env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, args...); err != nil {
		t.Fatal(err)
	}
	select {
	case m := <-ch:
		t.Fatalf("verify talked to the agent: %q", m)
	default:
	}
	got, _ := os.ReadFile(argsOut)
	if strings.TrimSpace(string(got)) != strings.Join(args, "\n") {
		t.Fatalf("ssh-keygen args %q", got)
	}
}

func TestPickKeygenExitCode(t *testing.T) {
	picked := testKey(t)
	reply := sshwire.AppendString(sshwire.AppendString([]byte{6}, []byte("git")), picked.Marshal())
	sock, _ := pickAgent(t, reply)
	script := filepath.Join(t.TempDir(), "ssh-keygen")
	os.WriteFile(script, []byte("#!/bin/sh\nexit 3\n"), 0o755)
	env := append([]string{"AGENT_SIGN_PREFER=git"}, noGitConfig...)
	err := runEnv(t, sock, script, env, "-Y", "sign", "-n", "git", "-f", "orig", "-U", payloadFile(t, "x"))
	if ee, ok := err.(*exec.ExitError); !ok || ee.ExitCode() != 3 {
		t.Fatalf("exit: %v", err)
	}
}

// funcAgent answers each message with reply(msg).
func funcAgent(t *testing.T, reply func(msg []byte) []byte) string {
	dir, err := os.MkdirTemp("/tmp", "sesg")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "a.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				for {
					var lb [4]byte
					if _, err := io.ReadFull(c, lb[:]); err != nil {
						return
					}
					msg := make([]byte, binary.BigEndian.Uint32(lb[:]))
					if _, err := io.ReadFull(c, msg); err != nil {
						return
					}
					out := reply(msg)
					c.Write(append(sshwire.AppendUint32(nil, uint32(len(out))), out...))
				}
			}(c)
		}
	}()
	return sock
}

// signAnyAgent signs sign-any requests with a real key, and refuses everything else
// but the payload. got returns the extension names it received, in order.
func signAnyAgent(t *testing.T, k *ecdsa.PrivateKey) (sock string, got func() []string) {
	signer, err := ssh.NewSignerFromKey(k)
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var names []string
	got = func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), names...)
	}
	sock = funcAgent(t, func(msg []byte) []byte {
		r := sshwire.NewReader(msg[1:])
		name := string(r.String())
		mu.Lock()
		names = append(names, name)
		mu.Unlock()
		switch name {
		case extPayload:
			return []byte{6}
		case extSignAny:
			if list := string(r.String()); list != "yk-git,git" {
				return []byte{5}
			}
			data := r.String()
			sig, err := signer.Sign(rand.Reader, data)
			if err != nil {
				return []byte{5}
			}
			out := sshwire.AppendString([]byte{6}, []byte("git"))
			out = sshwire.AppendString(out, signer.PublicKey().Marshal())
			return sshwire.AppendString(out, ssh.Marshal(sig))
		}
		return []byte{5}
	})
	return sock, got
}

func TestSignAnyWritesAVerifiableSignature(t *testing.T) {
	realKeygen, err := exec.LookPath("ssh-keygen")
	if err != nil {
		t.Skip("no ssh-keygen")
	}
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sock, got := signAnyAgent(t, k)
	keygen, argsOut, _ := keyKeygen(t)
	pf := payloadFile(t, "tree abc\nauthor A <a@b> 1 +0000\n\nRace\n")
	env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "/nonexistent.pub", "-U", pf); err != nil {
		t.Fatal(err)
	}
	if strings.Join(got(), ",") != extPayload+","+extSignAny {
		t.Fatalf("messages %v", got())
	}
	if _, err := os.Stat(argsOut); err == nil {
		t.Fatal("ssh-keygen ran")
	}
	// The real ssh-keygen accepts the file as a git signature by that key.
	cmd := exec.Command(realKeygen, "-Y", "check-novalidate", "-n", "git", "-s", pf+".sig")
	msg, _ := os.Open(pf)
	defer msg.Close()
	cmd.Stdin = msg
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("check-novalidate: %v %s", err, out)
	}
	pub, _ := ssh.NewPublicKey(&k.PublicKey)
	allowed := filepath.Join(t.TempDir(), "allowed")
	os.WriteFile(allowed, []byte("a@b "+strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))+"\n"), 0o600)
	cmd = exec.Command(realKeygen, "-Y", "verify", "-f", allowed, "-I", "a@b", "-n", "git", "-s", pf+".sig")
	msg2, _ := os.Open(pf)
	defer msg2.Close()
	cmd.Stdin = msg2
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("verify: %v %s", err, out)
	}
}

func TestSignAnyNotApprovedSignsNothing(t *testing.T) {
	sock := funcAgent(t, func(msg []byte) []byte {
		r := sshwire.NewReader(msg[1:])
		switch string(r.String()) {
		case extPayload:
			return []byte{6}
		case extSignAny:
			return []byte{28}
		}
		return []byte{5}
	})
	keygen, argsOut, _ := keyKeygen(t)
	pf := payloadFile(t, "tree abc\n")
	env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "/x.pub", pf); err == nil {
		t.Fatal("a denied request exited 0")
	}
	if _, err := os.Stat(argsOut); err == nil {
		t.Fatal("ssh-keygen ran after a denial")
	}
	if _, err := os.Stat(pf + ".sig"); err == nil {
		t.Fatal("a signature file was written")
	}
}

func TestSignAnyBadSignatureSignsNothing(t *testing.T) {
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	other, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	signer, _ := ssh.NewSignerFromKey(k)
	otherPub, _ := ssh.NewPublicKey(&other.PublicKey)
	sock := funcAgent(t, func(msg []byte) []byte {
		r := sshwire.NewReader(msg[1:])
		switch string(r.String()) {
		case extPayload:
			return []byte{6}
		case extSignAny:
			r.String()
			sig, _ := signer.Sign(rand.Reader, r.String())
			out := sshwire.AppendString([]byte{6}, []byte("git"))
			out = sshwire.AppendString(out, otherPub.Marshal()) // not the key that signed
			return sshwire.AppendString(out, ssh.Marshal(sig))
		}
		return []byte{5}
	})
	keygen, _, _ := keyKeygen(t)
	pf := payloadFile(t, "tree abc\n")
	env := append([]string{"AGENT_SIGN_PREFER=yk-git,git"}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "/x.pub", pf); err == nil {
		t.Fatal("a bad signature exited 0")
	}
	if _, err := os.Stat(pf + ".sig"); err == nil {
		t.Fatal("a signature file was written")
	}
}

// skipSignAny returns the next message on ch that is not a sign-any (which pickAgent refuses,
// as an older relay does).
func skipSignAny(ch chan []byte) []byte {
	for {
		m := <-ch
		if !strings.Contains(string(m), extSignAny) {
			return m
		}
	}
}

// gitRepo makes a repo with the given remotes (name, URL pairs) and returns its folder.
func gitRepo(t *testing.T, remotes ...string) string {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("no git")
	}
	dir := t.TempDir()
	cmds := [][]string{{"init", "-q"}}
	for i := 0; i+1 < len(remotes); i += 2 {
		cmds = append(cmds, []string{"remote", "add", remotes[i], remotes[i+1]})
	}
	for _, a := range cmds {
		c := exec.Command("git", a...)
		c.Dir = dir
		c.Env = append(os.Environ(), noGitConfig...)
		if out, err := c.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", a, err, out)
		}
	}
	return dir
}

func payloadMsg(payload, remote string) string {
	m := sshwire.AppendString([]byte{27}, []byte(extPayload))
	m = sshwire.AppendString(m, []byte(payload))
	if remote != "" {
		m = sshwire.AppendString(m, []byte(remote))
	}
	return string(m)
}

// The payload goes with the remote "origin", without its token.
func TestSignSendsRemote(t *testing.T) {
	cases := []struct {
		name    string
		remotes []string
		want    string
	}{
		{"origin with a token", []string{"upstream", "https://github.com/up/x.git", "origin", "https://me:ghp_secret@github.com/acme/widgets.git?t=1#f"}, "https://github.com/acme/widgets.git"},
		{"the only remote", []string{"fork", "git@github.com:acme/widgets.git"}, "github.com:acme/widgets.git"},
		{"two remotes, no origin", []string{"a", "https://a.example/x", "b", "https://b.example/y"}, ""},
		{"no remote", nil, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			sock, ch := fakeAgent(t, 6)
			keygen, _ := fakeKeygen(t)
			dir := gitRepo(t, c.remotes...)
			env := append([]string{"AGENT_SIGN_PREFER=", "TEST_DIR=" + dir}, noGitConfig...)
			if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "k", payloadFile(t, "tree abc\n")); err != nil {
				t.Fatal(err)
			}
			if got := string(<-ch); got != payloadMsg("tree abc\n", c.want) {
				t.Fatalf("agent got %q", got)
			}
		})
	}
}

// A relay that refuses the remote (an older relay) gets the payload alone.
func TestSignRemoteRefusedSendsPayloadAlone(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sesg")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	sock := filepath.Join(dir, "a.sock")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	alone := payloadMsg("x", "")
	ch := make(chan string, 4)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			var lb [4]byte
			if _, err := io.ReadFull(c, lb[:]); err == nil {
				msg := make([]byte, binary.BigEndian.Uint32(lb[:]))
				io.ReadFull(c, msg)
				ch <- string(msg)
				reply := byte(5)
				if string(msg) == alone {
					reply = 6
				}
				c.Write([]byte{0, 0, 0, 1, reply})
			}
			c.Close()
		}
	}()
	keygen, out := fakeKeygen(t)
	repo := gitRepo(t, "origin", "https://github.com/acme/widgets")
	env := append([]string{"AGENT_SIGN_PREFER=", "TEST_DIR=" + repo}, noGitConfig...)
	if err := runEnv(t, sock, keygen, env, "-Y", "sign", "-n", "git", "-f", "k", payloadFile(t, "x")); err != nil {
		t.Fatal(err)
	}
	if got := <-ch; got != payloadMsg("x", "https://github.com/acme/widgets") {
		t.Fatalf("first message %q", got)
	}
	if got := <-ch; got != alone {
		t.Fatalf("second message %q", got)
	}
	if _, err := os.Stat(out); err != nil {
		t.Fatal("ssh-keygen did not run")
	}
}

func TestCleanRemote(t *testing.T) {
	for in, want := range map[string]string{
		"https://github.com/acme/w.git":                        "https://github.com/acme/w.git",
		"https://x-access-token:tok@github.com/a/b":            "https://github.com/a/b",
		"https://tok@github.com/a/b?private=1#x":               "https://github.com/a/b",
		"ssh://git@host.example:2222/a/b.git":                  "ssh://host.example:2222/a/b.git",
		"git@github.com:acme/w.git":                            "github.com:acme/w.git",
		"tok@host:/srv/git/w":                                  "host:/srv/git/w",
		"/srv/git/w.git":                                       "/srv/git/w.git",
		"../w":                                                 "../w",
		"  https://github.com/a/b \n":                          "https://github.com/a/b",
		"https://github.com/a\x1b[2Jb":                         "",
		"https://github.com/" + strings.Repeat("a", maxRemote): "",
		"": "",
	} {
		if got := cleanRemote(in); got != want {
			t.Errorf("cleanRemote(%q) = %q, want %q", in, got, want)
		}
	}
}
