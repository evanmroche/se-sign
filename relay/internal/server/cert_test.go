package server

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/certcmd"
	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// certHarness pairs the keys login, git, and ssh-ca.
func certHarness(t *testing.T) (*harness, *ecdsa.PrivateKey, ssh.PublicKey) {
	h := newHarness(t, nil)
	key, code := h.newLink()
	h.relayPub = key
	ca := p256(t)
	caPub, _ := ssh.NewPublicKey(&ca.PublicKey)
	body := h.pairBodyKeys(code, map[string]string{
		"login":  authorizedLine(h.loginPub, "iphone-agent-sign-login"),
		"git":    authorizedLine(h.gitPub, "iphone-agent-sign-git"),
		"ssh-ca": authorizedLine(caPub, "iphone-agent-sign-ca"),
	})
	if st, b := h.raw("POST", "/v1/pair", body, nil); st != 200 {
		t.Fatalf("pair: %d %s", st, b)
	}
	return h, ca, caPub
}

func ed25519Pub(t *testing.T) ssh.PublicKey {
	pk, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pub, err := ssh.NewPublicKey(pk)
	if err != nil {
		t.Fatal(err)
	}
	return pub
}

type certOpts struct {
	key        ssh.PublicKey
	signer     *ecdsa.PrivateKey
	certType   uint32
	after      time.Time
	before     time.Time
	principals []string
	keyID      string            // empty means the key ID the phone writes
	exts       map[string]string // nil means permit-pty only
	critical   map[string]string
}

// testPrincipal is the principal for the harness relay, named test-relay.
const testPrincipal = "agent-sign-test-relay"

// makeCert builds and signs a certificate the way the phone does.
func makeCert(t *testing.T, id string, o certOpts) []byte {
	t.Helper()
	now := time.Now()
	if o.certType == 0 {
		o.certType = ssh.UserCert
	}
	if o.after.IsZero() {
		o.after = now.Add(-60 * time.Second)
	}
	if o.before.IsZero() {
		o.before = now.Add(time.Hour)
	}
	if o.principals == nil {
		o.principals = []string{testPrincipal}
	}
	if o.keyID == "" {
		o.keyID = "agent-sign test-relay req=" + id + " until=" + strconv.FormatInt(o.before.Unix(), 10)
	}
	if o.exts == nil {
		o.exts = map[string]string{"permit-pty": ""}
	}
	serial := make([]byte, 8)
	rand.Read(serial)
	var ser uint64
	for _, b := range serial {
		ser = ser<<8 | uint64(b)
	}
	c := &ssh.Certificate{
		Key:             o.key,
		Serial:          ser,
		CertType:        o.certType,
		KeyId:           o.keyID,
		ValidPrincipals: o.principals,
		ValidAfter:      uint64(o.after.Unix()),
		ValidBefore:     uint64(o.before.Unix()),
		Permissions:     ssh.Permissions{CriticalOptions: o.critical, Extensions: o.exts},
	}
	signer, err := ssh.NewSignerFromKey(o.signer)
	if err != nil {
		t.Fatal(err)
	}
	if len(o.principals) == 0 {
		// SignCert refuses a certificate with no principals, so sign this one by hand: the bytes
		// are the certificate without its last field, the (empty) signature string.
		c.Nonce = make([]byte, 32)
		rand.Read(c.Nonce)
		c.SignatureKey = signer.PublicKey()
		blob := c.Marshal()
		if c.Signature, err = signer.Sign(rand.Reader, blob[:len(blob)-4]); err != nil {
			t.Fatal(err)
		}
		return c.Marshal()
	}
	if err := c.SignCert(rand.Reader, signer); err != nil {
		t.Fatal(err)
	}
	return c.Marshal()
}

// certMsg is the framed agent message for cert@agent-sign.evanmroche.com.
func certMsg(name string, keyBlob []byte) []byte {
	msg := []byte{agentExtension}
	msg = sshwire.AppendString(msg, []byte(extCert))
	msg = sshwire.AppendString(msg, []byte(name))
	msg = sshwire.AppendString(msg, keyBlob)
	return append(sshwire.AppendUint32(nil, uint32(len(msg))), msg...)
}

// rawCert sends cert@ on a new connection and returns the raw reply frame,
// length prefix included.
func rawCert(t *testing.T, sock, name string, keyBlob []byte) chan []byte {
	ch := make(chan []byte, 1)
	c, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	go func() {
		c.SetDeadline(time.Now().Add(10 * time.Second))
		if _, err := c.Write(certMsg(name, keyBlob)); err != nil {
			ch <- nil
			return
		}
		lb := make([]byte, 4)
		if _, err := ioReadFull(c, lb); err != nil {
			ch <- nil
			return
		}
		n := int(lb[0])<<24 | int(lb[1])<<16 | int(lb[2])<<8 | int(lb[3])
		b := make([]byte, n)
		if _, err := ioReadFull(c, b); err != nil {
			ch <- nil
			return
		}
		ch <- append(lb, b...)
	}()
	return ch
}

func ioReadFull(c net.Conn, b []byte) (int, error) {
	n := 0
	for n < len(b) {
		m, err := c.Read(b[n:])
		n += m
		if err != nil {
			return n, err
		}
	}
	return n, nil
}

func waitBytes(t *testing.T, ch chan []byte) []byte {
	t.Helper()
	select {
	case b := <-ch:
		if b == nil {
			t.Fatal("no reply from the agent")
		}
		return b
	case <-time.After(8 * time.Second):
		t.Fatal("agent did not answer")
	}
	return nil
}

var failureFrame = []byte{0, 0, 0, 1, agentFailure}

func TestCertFlow(t *testing.T) {
	h, ca, caPub := certHarness(t)
	eph := ed25519Pub(t)
	ch := rawCert(t, h.sock, "ssh-ca", eph.Marshal())

	r := h.waitPending(1)[0]
	if r.Key != "ssh-ca" || r.PublicKey != base64.StdEncoding.EncodeToString(caPub.Marshal()) ||
		r.Data != base64.StdEncoding.EncodeToString(eph.Marshal()) || r.Payload != nil || r.Flags != 0 {
		t.Fatalf("request: %+v", r)
	}
	// h.get checks the relay signature header too.
	if g := h.get(r.ID); g.Data != r.Data || g.State != StatePending {
		t.Fatalf("get: %+v", g)
	}
	blob := makeCert(t, r.ID, certOpts{key: eph, signer: ca})
	if st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	got := waitBytes(t, ch)
	// Exactly: uint32 length, byte SUCCESS, string certificate.
	want := sshwire.AppendString([]byte{agentSuccess}, blob)
	want = append(sshwire.AppendUint32(nil, uint32(len(want))), want...)
	if !bytes.Equal(got, want) {
		t.Fatalf("reply bytes differ:\n got %x\nwant %x", got, want)
	}
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		t.Fatal(err)
	}
	cert := pub.(*ssh.Certificate)
	checker := ssh.CertChecker{IsUserAuthority: func(a ssh.PublicKey) bool { return bytes.Equal(a.Marshal(), caPub.Marshal()) }}
	if !checker.IsUserAuthority(cert.SignatureKey) {
		t.Fatal("authority")
	}
	if err := checker.CheckCert(testPrincipal, cert); err != nil {
		t.Fatal(err)
	}
	if h.get(r.ID).State != StateApproved {
		t.Fatal("not approved")
	}
	if !strings.Contains(h.logs.String(), "request id="+r.ID+" key=ssh-ca") {
		t.Fatalf("journal: %s", h.logs.String())
	}
}

func TestCertRefusals(t *testing.T) {
	h, ca, _ := certHarness(t)
	eph := ed25519Pub(t)
	ch := rawCert(t, h.sock, "ssh-ca", eph.Marshal())
	r := h.waitPending(1)[0]
	now := time.Now()
	inHour := now.Add(time.Hour)
	otherID := newID()

	bad := map[string][]byte{
		"other key":  makeCert(t, r.ID, certOpts{key: ed25519Pub(t), signer: ca}),
		"login key":  makeCert(t, r.ID, certOpts{key: eph, signer: h.login}),
		"expired":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, after: time.Now().Add(-2 * time.Hour), before: time.Now().Add(-time.Hour)}),
		"not yet":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, after: time.Now().Add(time.Hour), before: time.Now().Add(2 * time.Hour)}),
		"host cert":  makeCert(t, r.ID, certOpts{key: eph, signer: ca, certType: ssh.HostCert}),
		"two names":  makeCert(t, r.ID, certOpts{key: eph, signer: ca, principals: []string{"a", "b"}}),
		"no names":   makeCert(t, r.ID, certOpts{key: eph, signer: ca, principals: []string{}}),
		"plain sig":  mustDecode(t, sigBlob(t, ca, eph.Marshal())),
		"plain key":  eph.Marshal(),
		"empty blob": nil,
		// The rules for what the phone builds.
		"ten years":        makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: now.Add(10 * 365 * 24 * time.Hour)}),
		"8h06m":            makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: now.Add(8*time.Hour + 6*time.Minute)}),
		"wrong principal":  makeCert(t, r.ID, certOpts{key: eph, signer: ca, principals: []string{"root"}}),
		"other relay":      makeCert(t, r.ID, certOpts{key: eph, signer: ca, principals: []string{"agent-sign-other"}}),
		"until differs":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: inHour, keyID: "agent-sign test-relay req=" + r.ID + " until=" + strconv.FormatInt(inHour.Unix()+1, 10)}),
		"other request":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: inHour, keyID: "agent-sign test-relay req=" + otherID + " until=" + strconv.FormatInt(inHour.Unix(), 10)}),
		"other relay id":   makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: inHour, keyID: "agent-sign other req=" + r.ID + " until=" + strconv.FormatInt(inHour.Unix(), 10)}),
		"once for an hour": makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: inHour, keyID: "agent-sign test-relay req=" + r.ID + " until=" + strconv.FormatInt(inHour.Unix(), 10) + " once"}),
		"key ID suffix":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: inHour, keyID: "agent-sign test-relay req=" + r.ID + " until=" + strconv.FormatInt(inHour.Unix(), 10) + " x"}),
		"port forwarding":  makeCert(t, r.ID, certOpts{key: eph, signer: ca, exts: map[string]string{"permit-pty": "", "permit-port-forwarding": ""}}),
		"no extensions":    makeCert(t, r.ID, certOpts{key: eph, signer: ca, exts: map[string]string{}}),
		"pty with value":   makeCert(t, r.ID, certOpts{key: eph, signer: ca, exts: map[string]string{"permit-pty": "x"}}),
		"source-address":   makeCert(t, r.ID, certOpts{key: eph, signer: ca, critical: map[string]string{"source-address": "10.0.0.30"}}),
		"started long ago": makeCert(t, r.ID, certOpts{key: eph, signer: ca, after: now.Add(-time.Hour)}),
		"starts later":     makeCert(t, r.ID, certOpts{key: eph, signer: ca, after: now.Add(5 * time.Minute)}),
	}
	// A tampered signature: flip the last byte.
	tampered := makeCert(t, r.ID, certOpts{key: eph, signer: ca})
	tampered[len(tampered)-1] ^= 1
	bad["tampered"] = tampered
	for name, blob := range bad {
		if st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 400 {
			t.Errorf("%s: %d %s", name, st, b)
		}
	}
	if h.get(r.ID).State != StatePending {
		t.Fatal("a bad answer ended the request")
	}
	// Deny: the client gets FAILURE.
	if st, b := h.answer(r.ID, false, ""); st != 200 {
		t.Fatalf("deny: %d %s", st, b)
	}
	if got := waitBytes(t, ch); !bytes.Equal(got, failureFrame) {
		t.Fatalf("deny reply %x", got)
	}

	// Refused at once, with no request made.
	casePub := ed25519Pub(t)
	cert := makeCert(t, "x", certOpts{key: casePub, signer: ca})
	for name, c := range map[string]struct {
		key  string
		blob []byte
	}{
		"unpaired name":  {"other", casePub.Marshal()},
		"cert as key":    {"ssh-ca", cert},
		"garbage key":    {"ssh-ca", []byte("not a key")},
		"empty key name": {"", casePub.Marshal()},
	} {
		if got := waitBytes(t, rawCert(t, h.sock, c.key, c.blob)); !bytes.Equal(got, failureFrame) {
			t.Errorf("%s: reply %x", name, got)
		}
	}
	if n := len(h.pending()); n != 0 {
		t.Fatalf("refused cert requests made %d requests", n)
	}
}

func mustDecode(t *testing.T, s string) []byte {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestCertTimeout(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.TimeoutSeconds = 1 })
	key, code := h.newLink()
	h.relayPub = key
	ca := p256(t)
	caPub, _ := ssh.NewPublicKey(&ca.PublicKey)
	if st, b := h.raw("POST", "/v1/pair", h.pairBodyKeys(code, map[string]string{"ssh-ca": authorizedLine(caPub, "c")}), nil); st != 200 {
		t.Fatalf("pair: %d %s", st, b)
	}
	if got := waitBytes(t, rawCert(t, h.sock, "ssh-ca", ed25519Pub(t).Marshal())); !bytes.Equal(got, failureFrame) {
		t.Fatalf("timeout reply %x", got)
	}
}

func TestCertCommand(t *testing.T) {
	h, ca, caPub := certHarness(t)
	dir := t.TempDir()
	eph := ed25519Pub(t)
	in := filepath.Join(dir, "id_ed25519.pub")
	out := filepath.Join(dir, "id_ed25519-cert.pub")
	line := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(eph))) + " agent@build-vm\n"
	if err := os.WriteFile(in, []byte(line), 0o644); err != nil {
		t.Fatal(err)
	}

	var stderr bytes.Buffer
	done := make(chan int, 1)
	go func() {
		done <- certcmd.Run([]string{"-key", "ssh-ca", "-in", in, "-out", out, "-sock", h.sock}, &stderr)
	}()
	r := h.waitPending(1)[0]
	blob := makeCert(t, r.ID, certOpts{key: eph, signer: ca})
	if st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	select {
	case code := <-done:
		if code != 0 {
			t.Fatalf("exit %d: %s", code, stderr.String())
		}
	case <-time.After(8 * time.Second):
		t.Fatal("agent-sign cert did not finish")
	}
	fi, err := os.Stat(out)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", fi.Mode().Perm())
	}
	b, _ := os.ReadFile(out)
	want := "ssh-ed25519-cert-v01@openssh.com " + base64.StdEncoding.EncodeToString(blob) + " agent@build-vm\n"
	if string(b) != want {
		t.Fatalf("file:\n%s\nwant:\n%s", b, want)
	}
	if _, err := exec.LookPath("ssh-keygen"); err == nil {
		o, err := exec.Command("ssh-keygen", "-L", "-f", out).CombinedOutput()
		if err != nil {
			t.Fatalf("ssh-keygen -L: %v\n%s", err, o)
		}
		s := string(o)
		if !strings.Contains(s, "user certificate") || !strings.Contains(s, testPrincipal) ||
			!strings.Contains(s, ssh.FingerprintSHA256(caPub)) {
			t.Fatalf("ssh-keygen -L output:\n%s", s)
		}
	} else {
		t.Log("ssh-keygen not found, skipped -L check")
	}

	// A denial: exit 1 with the fixed message, and no file written.
	out2 := filepath.Join(dir, "deny-cert.pub")
	stderr.Reset()
	go func() {
		done <- certcmd.Run([]string{"-key", "ssh-ca", "-in", in, "-out", out2, "-sock", h.sock}, &stderr)
	}()
	r = h.waitPending(1)[0]
	h.answer(r.ID, false, "")
	if code := <-done; code != 1 || stderr.String() != "agent-sign: certificate refused or timed out\n" {
		t.Fatalf("deny: exit %d %q", code, stderr.String())
	}
	if _, err := os.Stat(out2); !os.IsNotExist(err) {
		t.Fatalf("deny wrote a file: %v", err)
	}
	left, _ := filepath.Glob(filepath.Join(dir, ".agent-sign-cert-*"))
	if len(left) != 0 {
		t.Fatalf("temp files left: %v", left)
	}
}

// TestCertEightHours accepts the longest time the card offers.
func TestCertEightHours(t *testing.T) {
	h, ca, _ := certHarness(t)
	eph := ed25519Pub(t)
	ch := rawCert(t, h.sock, "ssh-ca", eph.Marshal())
	r := h.waitPending(1)[0]
	blob := makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: time.Now().Add(8 * time.Hour)})
	if st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	if got := waitBytes(t, ch); bytes.Equal(got, failureFrame) {
		t.Fatal("8-hour certificate refused")
	}
}

// A one-time certificate: one login may start in the next 60 seconds.
func TestCertOnce(t *testing.T) {
	h, ca, _ := certHarness(t)
	eph := ed25519Pub(t)
	ch := rawCert(t, h.sock, "ssh-ca", eph.Marshal())
	r := h.waitPending(1)[0]
	before := time.Now().Add(60 * time.Second)
	keyID := "agent-sign test-relay req=" + r.ID + " until=" + strconv.FormatInt(before.Unix(), 10) + " once"
	blob := makeCert(t, r.ID, certOpts{key: eph, signer: ca, before: before, keyID: keyID})
	if st, b := h.answer(r.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	if got := waitBytes(t, ch); bytes.Equal(got, failureFrame) {
		t.Fatal("one-time certificate refused")
	}
}
