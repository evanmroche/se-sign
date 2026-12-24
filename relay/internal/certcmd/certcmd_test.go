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

// fakeAgent answers cert and cert-any like the relay. It signs with a test CA and records the
// key names it was asked for.
type fakeAgent struct {
	anyMode  string // cert-any: "ok": yk-ca signs, "deny": denied, "none": no device was asked
	anyLists []string
	ca       ssh.Signer
	mu       sync.Mutex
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
			out = sshwire.AppendString([]byte{agentSuccess}, []byte("yk-ca"))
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

func setup(t *testing.T, anyMode string) (*fakeAgent, string, string, string) {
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
	f := &fakeAgent{anyMode: anyMode, ca: ca}
	go f.serve(t, l)
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	sp, _ := ssh.NewPublicKey(pub)
	in := filepath.Join(dir, "key.pub")
	if err := os.WriteFile(in, ssh.MarshalAuthorizedKey(sp), 0o600); err != nil {
		t.Fatal(err)
	}
	return f, sock, in, filepath.Join(dir, "key-cert.pub")
}

func TestOneKeyIsAskedAlone(t *testing.T) {
	f, sock, in, out := setup(t, "ok")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if len(f.anyLists) != 0 || len(f.certKeys) != 1 || f.certKeys[0] != "ssh-ca" {
		t.Fatalf("certKeys=%v", f.certKeys)
	}
}

func TestListAsksAllAtOnce(t *testing.T) {
	f, sock, in, out := setup(t, "ok")
	var stderr bytes.Buffer
	if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if len(f.anyLists) != 1 || f.anyLists[0] != "yk-ca,ssh-ca" || len(f.certKeys) != 0 {
		t.Fatalf("anyLists=%v certKeys=%v", f.anyLists, f.certKeys)
	}
	if !strings.Contains(stderr.String(), "signed by yk-ca") {
		t.Fatalf("stderr=%q", stderr.String())
	}
	if b, err := os.ReadFile(out); err != nil || !strings.HasPrefix(string(b), "ssh-ed25519-cert-v01@openssh.com ") {
		t.Fatalf("cert file %q, %v", b, err)
	}
}

func TestFailedListAsksNoMore(t *testing.T) {
	for mode, want := range map[string]string{"deny": ErrRefused.Error(), "none": errNotAsked.Error()} {
		f, sock, in, out := setup(t, mode)
		var stderr bytes.Buffer
		if code := Run([]string{"-key", "yk-ca,ssh-ca", "-in", in, "-out", out, "-sock", sock}, &stderr); code != 1 {
			t.Fatalf("%s: exit %d, want 1: %s", mode, code, stderr.String())
		}
		if len(f.certKeys) != 0 || len(f.anyLists) != 1 || !strings.Contains(stderr.String(), want) {
			t.Fatalf("%s: anyLists=%v certKeys=%v stderr=%q", mode, f.anyLists, f.certKeys, stderr.String())
		}
		if _, err := os.Stat(out); err == nil {
			t.Fatalf("%s: a certificate file was written", mode)
		}
	}
}
