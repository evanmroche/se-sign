package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestLockFile(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target")
	if err := os.WriteFile(target, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, to := range map[string]string{"link": target, "dangling": filepath.Join(dir, "none")} {
		p := filepath.Join(dir, name)
		if err := os.Symlink(to, p); err != nil {
			t.Fatal(err)
		}
		if f, err := lockFile(p); err == nil {
			f.Close()
			t.Errorf("%s: a symlink was accepted", name)
		}
	}
	if _, err := os.Lstat(filepath.Join(dir, "none")); !os.IsNotExist(err) {
		t.Error("the lock made a file through a symlink")
	}
}

func TestCheckOwner(t *testing.T) {
	dir := t.TempDir()
	uid := os.Getuid()
	if uid == 0 {
		uid = 12345
		if err := os.Chown(dir, uid, uid); err != nil {
			t.Fatal(err)
		}
	}
	if err := checkOwner(dir, uid); err != nil {
		t.Fatalf("the owner: %v", err)
	}
	if err := checkOwner(dir, 0); err == nil || !strings.Contains(err.Error(), dir) {
		t.Fatalf("root on another user's folder: %v", err)
	}
	if err := checkOwner("/", 0); err != nil {
		t.Fatalf("root on its own folder: %v", err)
	}
}

// pairDevice pairs a throwaway device over HTTP and returns the blob of its one key.
func (r *relayProc) pairDevice(addr string) []byte {
	r.t.Helper()
	out, err := r.command("pair", "-run", r.run).Output()
	if err != nil {
		r.t.Fatal(err)
	}
	link, err := url.Parse(strings.SplitN(string(out), "\n", 2)[0])
	if err != nil {
		r.t.Fatal(err)
	}
	newKey := func() *ecdsa.PrivateKey {
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			r.t.Fatal(err)
		}
		return k
	}
	point, err := newKey().PublicKey.Bytes()
	if err != nil {
		r.t.Fatal(err)
	}
	pub, err := ssh.NewPublicKey(&newKey().PublicKey)
	if err != nil {
		r.t.Fatal(err)
	}
	body, _ := json.Marshal(map[string]any{
		"code": link.Query().Get("code"), "device": "phone", "apns_token": "", "apns_env": "development",
		"transport_key": base64.StdEncoding.EncodeToString(point),
		"keys":          map[string]string{"git": strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub)))},
	})
	resp, err := http.Post("http://"+addr+"/v1/pair", "application/json", bytes.NewReader(body))
	if err != nil {
		r.t.Fatal(err)
	}
	defer resp.Body.Close()
	if b, _ := io.ReadAll(resp.Body); resp.StatusCode != 200 {
		r.t.Fatalf("pair: %d %s", resp.StatusCode, b)
	}
	return pub.Marshal()
}

// A stop answers the client of a pending request, and says so in the journal.
func TestStopFailsPendingRequest(t *testing.T) {
	r, addr, conf := newRelayProc(t)
	conf(addr, "")
	proc, log := r.start()
	blob := r.pairDevice(addr)

	c, err := net.Dial("unix", filepath.Join(r.run, "agent.sock"))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	// SSH_AGENTC_SIGN_REQUEST
	msg := append([]byte{13}, ssh.Marshal(struct {
		Key, Data []byte
		Flags     uint32
	}{blob, []byte("data"), 0})...)
	if _, err := c.Write(append(binary.BigEndian.AppendUint32(nil, uint32(len(msg))), msg...)); err != nil {
		t.Fatal(err)
	}
	for end := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if out, _ := r.command("status", "-run", r.run).Output(); strings.HasPrefix(string(out), "pending 1\n") {
			break
		}
		if time.Now().After(end) {
			t.Fatal("the request is not pending")
		}
	}
	proc.Process.Signal(syscall.SIGTERM)
	c.SetReadDeadline(time.Now().Add(10 * time.Second))
	// SSH_AGENT_FAILURE
	if b, err := io.ReadAll(c); err != nil || !bytes.Equal(b, []byte{0, 0, 0, 1, 5}) {
		t.Fatalf("reply: %v %v", b, err)
	}
	if err := proc.Wait(); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if !strings.Contains(log.String(), "result=failed") {
		t.Fatalf("journal:\n%s", log)
	}
}

// The real process limits the open connections of a source that allow_from refuses.
func TestServeLimitsConnections(t *testing.T) {
	r, addr, conf := newRelayProc(t)
	conf(addr, `,"allow_from":["10.0.0.2"]`)
	r.start()
	const limit = 32
	var open []net.Conn
	for i := 0; i <= limit; i++ {
		c, err := net.Dial("tcp", addr)
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		open = append(open, c)
	}
	last := open[limit]
	last.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := last.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the connection over the limit is open: %v", err)
	}
	open[0].SetReadDeadline(time.Now().Add(50 * time.Millisecond))
	if _, err := open[0].Read(make([]byte, 1)); !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a connection under the limit is closed: %v", err)
	}
}
