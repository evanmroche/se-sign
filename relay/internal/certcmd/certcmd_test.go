package certcmd

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/binary"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// fakeAgent answers pick and cert like the relay. pick returns pickName (or FAILURE
// when it is empty). cert signs with a test CA and records the key name it was asked for.
type fakeAgent struct {
	pickName string
	anyMode  string // "": no cert-any (an older relay), "ok": pickName signs, "deny": denied
	anyLists []string
	ca       ssh.Signer
	mu       sync.Mutex
	picks    []string
	certKeys []string
}

func (f *fakeAgent) serve(t *testing.T, l net.Listener) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go f.handle(t, c)
	}
}

func (f *fakeAgent) handle(t *testing.T, c net.Conn) {
	defer c.Close()
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		return
	}
	msg := make([]byte, binary.BigEndian.Uint32(lb[:]))
	if _, err := io.ReadFull(c, msg); err != nil {
		return
	}
	r := sshwire.NewReader(msg[1:])
	ext := string(r.String())
	var out []byte
	switch ext {
	case ExtPick:
		list := string(r.String())
		f.mu.Lock()
		f.picks = append(f.picks, list)
		f.mu.Unlock()
		if f.pickName == "" {
			out = []byte{agentFailure}
		} else {
			out = sshwire.AppendString([]byte{agentSuccess}, []byte(f.pickName))
			out = sshwire.AppendString(out, f.ca.PublicKey().Marshal())
		}
	case ExtCertAny:
		list := string(r.String())
		blob := r.String()
		f.mu.Lock()
		f.anyLists = append(f.anyLists, list)
		f.mu.Unlock()
		switch f.anyMode {
		case "ok":
			cert, ok := f.sign(blob)
			if !ok {
				out = []byte{agentFailure}
				break
			}
			out = sshwire.AppendString([]byte{agentSuccess}, []byte(f.pickName))
			out = sshwire.AppendString(out, cert)
		case "deny":
			out = []byte{agentExtensionFailure}
		default:
			out = []byte{agentFailure}
		}
	case ExtCert:
		name := string(r.String())
		blob := r.String()
		f.mu.Lock()
		f.certKeys = append(f.certKeys, name)
		f.mu.Unlock()
		cert, ok := f.sign(blob)
		if !ok {
			out = []byte{agentFailure}
			break
		}
		out = sshwire.AppendString([]byte{agentSuccess}, cert)
	default:
		out = []byte{agentFailure}
	}
	c.Write(append(sshwire.AppendUint32(nil, uint32(len(out))), out...))
}

func (f *fakeAgent) sign(blob []byte) ([]byte, bool) {
	{
		pub, err := ssh.ParsePublicKey(blob)
		if err != nil {
			return nil, false
		}
		cert := &ssh.Certificate{Key: pub, CertType: ssh.UserCert, KeyId: "test", ValidPrincipals: []string{"agent-sign-test"}, ValidBefore: ssh.CertTimeInfinity}
		if err := cert.SignCert(rand.Reader, f.ca); err != nil {
			return nil, false
		}
		return cert.Marshal(), true
	}
}

func setup(t *testing.T, pickName, anyMode string) (*fakeAgent, string, string, string) {
	t.Helper()
	_, caKey, _ := ed25519.GenerateKey(rand.Reader)
	ca, err := ssh.NewSignerFromKey(caKey)
	if err != nil {
		t.Fatal(err)
	}
	dir, err := os.MkdirTemp("", "certcmd")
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
	f := &fakeAgent{pickName: pickName, anyMode: anyMode, ca: ca}
	go f.serve(t, l)
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	sp, _ := ssh.NewPublicKey(pub)
	in := filepath.Join(dir, "key.pub")
	if err := os.WriteFile(in, ssh.MarshalAuthorizedKey(sp), 0o600); err != nil {
		t.Fatal(err)
	}
	return f, sock, in, filepath.Join(dir, "key-cert.pub")
}

func TestOneKeyMakesNoPick(t *testing.T) {
	f, sock, in, out := setup(t, "yk-ca", "ok")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if len(f.picks) != 0 || len(f.anyLists) != 0 || len(f.certKeys) != 1 || f.certKeys[0] != "ssh-ca" {
		t.Fatalf("picks=%v certKeys=%v", f.picks, f.certKeys)
	}
}

func TestListAsksAllAtOnce(t *testing.T) {
	f, sock, in, out := setup(t, "yk-ca", "ok")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if len(f.anyLists) != 1 || f.anyLists[0] != "yk-ca,ssh-ca" || len(f.picks) != 0 || len(f.certKeys) != 0 {
		t.Fatalf("anyLists=%v picks=%v certKeys=%v", f.anyLists, f.picks, f.certKeys)
	}
	if !strings.Contains(stderr.String(), "signed by yk-ca") {
		t.Fatalf("stderr=%q", stderr.String())
	}
	if b, err := os.ReadFile(out); err != nil || !strings.HasPrefix(string(b), "ssh-ed25519-cert-v01@openssh.com ") {
		t.Fatalf("cert file %q, %v", b, err)
	}
}

func TestDeniedListAsksNoMore(t *testing.T) {
	f, sock, in, out := setup(t, "yk-ca", "deny")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 1 {
		t.Fatalf("exit %d, want 1: %s", code, stderr.String())
	}
	if len(f.picks) != 0 || len(f.certKeys) != 0 {
		t.Fatalf("asked again: picks=%v certKeys=%v", f.picks, f.certKeys)
	}
}

func TestOlderRelayPicksThenAsksThePickedKey(t *testing.T) {
	f, sock, in, out := setup(t, "yk-ca", "")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if len(f.picks) != 1 || f.picks[0] != "yk-ca,ssh-ca" {
		t.Fatalf("picks=%v", f.picks)
	}
	if len(f.certKeys) != 1 || f.certKeys[0] != "yk-ca" {
		t.Fatalf("certKeys=%v", f.certKeys)
	}
	if !strings.Contains(stderr.String(), "asking yk-ca") {
		t.Fatalf("stderr=%q", stderr.String())
	}
	b, err := os.ReadFile(out)
	if err != nil || !strings.HasPrefix(string(b), "ssh-ed25519-cert-v01@openssh.com ") {
		t.Fatalf("cert file %q, %v", b, err)
	}
}

func TestFailedPickAsksNoCert(t *testing.T) {
	f, sock, in, out := setup(t, "", "")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 1 {
		t.Fatalf("exit %d, want 1: %s", code, stderr.String())
	}
	if len(f.certKeys) != 0 {
		t.Fatalf("certKeys=%v", f.certKeys)
	}
	if _, err := os.Stat(out); err == nil {
		t.Fatal("a certificate file was written")
	}
}
