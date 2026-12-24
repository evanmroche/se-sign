package server

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"math/big"
	"strings"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// certBind makes a bind whose host key is a host certificate with a key ID of size bytes.
func certBind(t *testing.T, sessID []byte, size int) []byte {
	t.Helper()
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	cert := &ssh.Certificate{Key: signer.PublicKey(), CertType: ssh.HostCert, KeyId: strings.Repeat("k", size),
		ValidPrincipals: []string{"host"}, ValidBefore: ssh.CertTimeInfinity}
	if err := cert.SignCert(rand.Reader, signer); err != nil {
		t.Fatal(err)
	}
	sig, err := signer.Sign(rand.Reader, sessID)
	if err != nil {
		t.Fatal(err)
	}
	return bindBytes(cert.Marshal(), sessID, ssh.Marshal(sig))
}

func bindBytes(hostKey, sessID, sig []byte) []byte {
	b := sshwire.AppendString(nil, hostKey)
	b = sshwire.AppendString(b, sessID)
	return append(sshwire.AppendString(b, sig), 0)
}

func goodBind(t *testing.T) []byte {
	t.Helper()
	_, k, _ := ed25519.GenerateKey(rand.Reader)
	return bindContents(t, k, []byte("session"), []byte("session"), false)
}

func TestBindLimits(t *testing.T) {
	st := &agentConn{}
	for i := 0; i < maxBinds; i++ {
		if why := st.addBind(goodBind(t)); why != "" {
			t.Fatalf("bind %d: %s", i+1, why)
		}
	}
	if why := st.addBind(goodBind(t)); why != "too many" {
		t.Fatalf("one bind over the count: %q", why)
	}

	// A host certificate of a normal size is accepted, a huge one is not.
	st = &agentConn{}
	if why := st.addBind(certBind(t, []byte("s"), 4000)); why != "" {
		t.Fatalf("host certificate: %s", why)
	}
	if why := st.addBind(certBind(t, []byte("s"), maxKeyBlob)); why != "too large" {
		t.Fatalf("huge host certificate: %q", why)
	}
	if why := st.addBind(bindBytes([]byte("k"), []byte("s"), make([]byte, maxKeyBlob+1))); why != "too large" {
		t.Fatalf("huge signature: %q", why)
	}
	if why := st.addBind(bindBytes([]byte("k"), make([]byte, maxSessID+1), nil)); why != "malformed" {
		t.Fatalf("long session ID: %q", why)
	}

	// All binds of a connection together have a limit too.
	st = &agentConn{}
	n := 0
	for ; st.addBind(certBind(t, []byte("s"), 15000)) == ""; n++ {
	}
	if n != 4 || st.bindBytes > maxBindBytes {
		t.Fatalf("%d binds, %d bytes", n, st.bindBytes)
	}
}

// rsaKey makes the blob of an RSA public key with a modulus of the given size. It has no
// private key.
func rsaKey(bits int) []byte {
	n := new(big.Int).Lsh(big.NewInt(1), uint(bits-1))
	n.SetBit(n, 0, 1)
	return ssh.Marshal(struct {
		Type string
		E, N *big.Int
	}{ssh.KeyAlgoRSA, big.NewInt(0xffffff), n})
}

// A huge modulus must be refused before the relay verifies with it: that work grows with the
// square of the size, and nothing can stop it.
func TestLargeRSAHostKeyIsNotVerified(t *testing.T) {
	for _, bits := range []int{16392, 32768, 100000, 1 << 20, 4 << 20} {
		sig := ssh.Marshal(&ssh.Signature{Format: ssh.KeyAlgoRSASHA256, Blob: make([]byte, bits/8)})
		want := "bad host key" // refused by its size in ssh.ParsePublicKey
		if bits/8 > maxKeyBlob {
			want = "too large"
		}
		if why := new(agentConn).addBind(bindBytes(rsaKey(bits), []byte("s"), sig)); why != want {
			t.Errorf("%d bits: %q, want %q", bits, why, want)
		}
	}
}

// After a refused bind the phone would see an incomplete list, so nothing is signed.
func TestRefusedBindStopsSignatures(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	c := h.client()
	if _, err := c.Extension(extSessionBind, certBind(t, []byte("s"), maxKeyBlob)); err == nil {
		t.Fatal("huge bind accepted")
	}
	if _, err := c.Extension(extSessionBind, goodBind(t)); err == nil {
		t.Fatal("bind accepted after a refused one")
	}
	if _, err := c.Sign(h.loginPub, []byte("x")); err == nil {
		t.Fatal("signed after a refused bind")
	}
	spoiled := &agentConn{badBind: "too large"}
	for name, m := range map[string][]byte{
		"cert":     certExtMsg("login", h.gitPub.Marshal()),
		"sign-any": signAnyMsg("git", sshsigData([]byte("x"))),
		"cert-any": certAnyMsg("login", h.gitPub.Marshal()),
	} {
		if b := h.s.handleAgentMsg(spoiled, m); !bytes.Equal(b, failure) {
			t.Fatalf("%s: reply %x", name, b)
		}
	}
	if n := strings.Count(h.logs.String(), "refused(session bind refused before: too large)"); n != 4 {
		t.Fatalf("%d refusals for the bind, want 4:\n%s", n, h.logs.String())
	}
	if len(h.s.reqs) != 0 {
		t.Fatal("a request was made")
	}
	// Another connection is not affected.
	ch := asyncSign(h.client(), h.loginPub, []byte("y"))
	h.answer(h.waitPending(1)[0].ID, true, sigBlob(t, h.login, []byte("y")))
	if res := waitResult(t, ch); res.err != nil {
		t.Fatal(res.err)
	}
}

func TestCertifyKeyLimit(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	for _, m := range [][]byte{certExtMsg("login", make([]byte, maxKeyBlob+1)), certAnyMsg("login", make([]byte, maxKeyBlob+1))} {
		if b := h.rawAgent(m); !bytes.Equal(b, failure) {
			t.Fatalf("reply %x", b)
		}
	}
	if n := strings.Count(h.logs.String(), "refused(bad cert"); n != 2 {
		t.Fatalf("%d refusals by size:\n%s", n, h.logs.String())
	}
}

// certExtMsg is certMsg without the length prefix.
func certExtMsg(name string, keyBlob []byte) []byte {
	return certMsg(name, keyBlob)[4:]
}
