package server

import (
	"bytes"
	"encoding/base64"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// certAnySetup pairs a phone with ssh-ca and a desk with yk-ca.
func certAnySetup(t *testing.T) (*harness, *signer, *signer) {
	h := newHarness(t, nil)
	phone := newSigner(t, "iphone", "ssh-ca", "git")
	desk := newSigner(t, "desk", "yk-ca", "yk-git")
	h.mustPair(phone)
	h.mustPair(desk)
	return h, phone, desk
}

func certAnyMsg(list string, keyBlob []byte) []byte {
	msg := sshwire.AppendString([]byte{agentExtension}, []byte(extCertAny))
	msg = sshwire.AppendString(msg, []byte(list))
	return sshwire.AppendString(msg, keyBlob)
}

func (h *harness) asyncCertAny(list string, keyBlob []byte) chan []byte {
	ch := make(chan []byte, 1)
	go func() { ch <- h.rawAgentWait(certAnyMsg(list, keyBlob), 10*time.Second) }()
	return ch
}

func parseCertAny(t *testing.T, b []byte) (string, []byte) {
	t.Helper()
	if len(b) == 0 || b[0] != agentSuccess {
		t.Fatalf("cert-any reply %x", b)
	}
	r := sshwire.NewReader(b[1:])
	name, cert := r.String(), r.String()
	if err := r.Done(); err != nil {
		t.Fatalf("cert-any reply: %v", err)
	}
	return string(name), cert
}

func TestCertAnyFirstApprovalWins(t *testing.T) {
	h, phone, desk := certAnySetup(t)
	eph := ed25519Pub(t)
	ch := h.asyncCertAny("yk-ca,ssh-ca", eph.Marshal())
	rd := h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	if rd.Key != "yk-ca" || rp.Key != "ssh-ca" || rd.Data != rp.Data || rd.Payload != nil {
		t.Fatalf("requests: %+v %+v", rd, rp)
	}
	if rd.Data != base64.StdEncoding.EncodeToString(eph.Marshal()) {
		t.Fatal("data is not the key to certify")
	}
	blob := makeCert(t, rd.ID, certOpts{key: eph, signer: desk.keys["yk-ca"]})
	if st, b := h.answerAs(desk, rd.ID, true, base64.StdEncoding.EncodeToString(blob)); st != 200 {
		t.Fatalf("desk answer: %d %s", st, b)
	}
	name, cert := parseCertAny(t, waitReply(t, ch))
	if name != "yk-ca" || !bytes.Equal(cert, blob) {
		t.Fatalf("winner %q", name)
	}
	pub, err := ssh.ParsePublicKey(cert)
	if err != nil || !bytes.Equal(pub.(*ssh.Certificate).SignatureKey.Marshal(), desk.pub("yk-ca").Marshal()) {
		t.Fatal("certificate not from the desk's CA")
	}
	// The phone's request ended with the group.
	if g := h.getAs(phone, rp.ID); g.State == StatePending {
		t.Fatalf("phone request still pending: %+v", g)
	}
}

func TestCertAnySkipsAKeyThatCannotSign(t *testing.T) {
	h, phone, desk := certAnySetup(t)
	// The YubiKey is out: the fresh report does not list yk-ca.
	if st, _ := h.presenceAs(desk, `{"active":true,"keys":["yk-git"]}`); st != 200 {
		t.Fatal("report")
	}
	eph := ed25519Pub(t)
	ch := h.asyncCertAny("yk-ca,ssh-ca", eph.Marshal())
	rp := h.waitPendingAs(phone)
	if len(rp.Others) != 0 || len(h.pendingAs(desk)) != 0 {
		t.Fatalf("desk asked: %+v", rp)
	}
	blob := makeCert(t, rp.ID, certOpts{key: eph, signer: phone.keys["ssh-ca"]})
	h.answerAs(phone, rp.ID, true, base64.StdEncoding.EncodeToString(blob))
	if name, _ := parseCertAny(t, waitReply(t, ch)); name != "ssh-ca" {
		t.Fatalf("winner %q", name)
	}
}

func TestCertAnyDenyIsExtensionFailure(t *testing.T) {
	h, phone, desk := certAnySetup(t)
	ch := h.asyncCertAny("yk-ca,ssh-ca", ed25519Pub(t).Marshal())
	h.waitPendingAs(desk)
	rp := h.waitPendingAs(phone)
	if st, _ := h.answerAs(phone, rp.ID, false, ""); st != 200 {
		t.Fatal("deny")
	}
	if b := waitReply(t, ch); !bytes.Equal(b, []byte{agentExtensionFailure}) {
		t.Fatalf("reply %x", b)
	}
}

func TestCertAnyRefusals(t *testing.T) {
	h, phone, desk := certAnySetup(t)
	eph := ed25519Pub(t).Marshal()
	certBlob := makeCert(t, "x", certOpts{key: ed25519Pub(t), signer: p256(t)})
	for name, msg := range map[string][]byte{
		"unknown keys":   certAnyMsg("nope,other", eph),
		"empty list":     certAnyMsg("", eph),
		"bad key":        certAnyMsg("ssh-ca", []byte("junk")),
		"is certificate": certAnyMsg("ssh-ca", certBlob),
		"trailing":       append(certAnyMsg("ssh-ca", eph), 0),
	} {
		if b := h.rawAgent(msg); !bytes.Equal(b, failure) {
			t.Errorf("%s: %x", name, b)
		}
	}
	if n := len(h.pendingAs(phone)) + len(h.pendingAs(desk)); n != 0 {
		t.Fatalf("%d requests made", n)
	}
}
