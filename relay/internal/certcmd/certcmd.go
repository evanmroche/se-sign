// Package certcmd is the client side of cert@se-sign.evanmroche.com: it asks the
// relay's agent socket for an OpenSSH user certificate that the phone signs.
//
//	se-sign cert -key <name>[,<name>...] -in <key.pub> -out <key-cert.pub> [-sock <path>]
//
// With several names it sends cert-any@se-sign.evanmroche.com: the relay asks every
// device that holds one of the keys at once, and the first approval wins. A device whose
// fresh presence report says it cannot sign now (a locked Mac, a YubiKey that is out) is
// not asked. An older relay without cert-any gets a pick (pick@se-sign.evanmroche.com)
// and then a cert request to the picked key.
package certcmd

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/se-sign/relay/internal/sshwire"
)

// ExtCert is the agent extension name.
const ExtCert = "cert@se-sign.evanmroche.com"

// ExtCertAny asks several keys at once. The first approval wins.
const ExtCertAny = "cert-any@se-sign.evanmroche.com"

// ExtPick picks one key of a candidate list by presence.
const ExtPick = "pick@se-sign.evanmroche.com"

// pickWait is how long the client waits for a pick. A pick needs no device.
const pickWait = 15 * time.Second

// Wait is how long the client waits for the relay's answer. The client reads no
// config, so this must stay above the largest timeout_seconds the relay accepts (70).
const Wait = 75 * time.Second

const (
	agentFailure          = 5
	agentSuccess          = 6
	agentExtension        = 27
	agentExtensionFailure = 28
	maxReply              = 256 << 10
)

// errNoCertAny means the relay made no cert-any request: an older relay, or a refusal.
// Asking another way is safe, because no device saw a request.
var errNoCertAny = errors.New("the relay made no cert-any request")

// ErrRefused means the relay answered FAILURE: the phone denied, the request
// expired, or the relay refused it.
var ErrRefused = errors.New("certificate refused or timed out")

// Request sends cert@se-sign.evanmroche.com for keyBlob to the agent at sock and
// returns the certificate blob. It waits at most wait for the answer.
func Request(sock, name string, keyBlob []byte, wait time.Duration) ([]byte, error) {
	msg := []byte{agentExtension}
	msg = sshwire.AppendString(msg, []byte(ExtCert))
	msg = sshwire.AppendString(msg, []byte(name))
	msg = sshwire.AppendString(msg, keyBlob)
	reply, err := roundTrip(sock, msg, wait)
	if err != nil {
		return nil, err
	}
	if reply[0] != agentSuccess {
		return nil, ErrRefused
	}
	r := sshwire.NewReader(reply[1:])
	cert := r.String()
	if r.Done() != nil {
		return nil, errors.New("malformed reply from the agent")
	}
	return append([]byte(nil), cert...), nil
}

// RequestAny sends cert-any@se-sign.evanmroche.com for keyBlob with the candidate
// list "a,b,c" and returns the name of the key that signed and the certificate blob.
func RequestAny(sock, list string, keyBlob []byte, wait time.Duration) (string, []byte, error) {
	msg := []byte{agentExtension}
	msg = sshwire.AppendString(msg, []byte(ExtCertAny))
	msg = sshwire.AppendString(msg, []byte(list))
	msg = sshwire.AppendString(msg, keyBlob)
	reply, err := roundTrip(sock, msg, wait)
	if err != nil {
		return "", nil, err
	}
	switch reply[0] {
	case agentSuccess:
	case agentFailure:
		return "", nil, errNoCertAny
	default:
		return "", nil, ErrRefused
	}
	r := sshwire.NewReader(reply[1:])
	name := r.String()
	cert := r.String()
	if r.Done() != nil || len(name) == 0 {
		return "", nil, errors.New("malformed reply from the agent")
	}
	return string(name), append([]byte(nil), cert...), nil
}

// Pick sends pick@se-sign.evanmroche.com with the candidate list "a,b,c" and
// returns the name of the key the relay chose.
func Pick(sock, list string) (string, error) {
	msg := []byte{agentExtension}
	msg = sshwire.AppendString(msg, []byte(ExtPick))
	msg = sshwire.AppendString(msg, []byte(list))
	reply, err := roundTrip(sock, msg, pickWait)
	if err != nil {
		return "", err
	}
	if reply[0] != agentSuccess {
		return "", errors.New("the relay picked no key: none of " + list + " is paired")
	}
	r := sshwire.NewReader(reply[1:])
	name := r.String()
	blob := r.String()
	if r.Done() != nil || len(name) == 0 || len(blob) == 0 {
		return "", errors.New("malformed pick reply from the agent")
	}
	return string(name), nil
}

// roundTrip sends one agent message on a new connection and returns the reply.
// A timeout is ErrRefused.
func roundTrip(sock string, msg []byte, wait time.Duration) ([]byte, error) {
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	frame := sshwire.AppendUint32(make([]byte, 0, 4+len(msg)), uint32(len(msg)))
	if _, err := c.Write(append(frame, msg...)); err != nil {
		return nil, err
	}
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return nil, ErrRefused
		}
		return nil, err
	}
	n := binary.BigEndian.Uint32(lb[:])
	if n == 0 || n > maxReply {
		return nil, errors.New("bad reply length from the agent")
	}
	reply := make([]byte, n)
	if _, err := io.ReadFull(c, reply); err != nil {
		return nil, err
	}
	return reply, nil
}

// Run is the se-sign cert subcommand. It returns the exit code.
func Run(args []string, stderr io.Writer) int {
	fl := flag.NewFlagSet("cert", flag.ContinueOnError)
	fl.SetOutput(stderr)
	key := fl.String("key", "", "name of the paired key that signs the certificate (for example ssh-ca), or a comma list to pick from by presence (for example yk-ca,ssh-ca)")
	in := fl.String("in", "", "public key to certify, in authorized_keys form")
	out := fl.String("out", "", "file to write the certificate to")
	sock := fl.String("sock", os.Getenv("SSH_AUTH_SOCK"), "agent socket (default $SSH_AUTH_SOCK)")
	if err := fl.Parse(args); err != nil {
		return 2
	}
	if *key == "" || *in == "" || *out == "" || fl.NArg() != 0 {
		fmt.Fprintln(stderr, "usage: se-sign cert -key <name>[,<name>...] -in <key.pub> -out <key-cert.pub> [-sock <path>]")
		return 2
	}
	if *sock == "" {
		fmt.Fprintln(stderr, "se-sign: no agent socket: set SSH_AUTH_SOCK or -sock")
		return 1
	}
	if err := run(*sock, *key, *in, *out, stderr); err != nil {
		fmt.Fprintln(stderr, "se-sign:", err)
		return 1
	}
	return 0
}

func run(sock, name, in, out string, stderr io.Writer) error {
	b, err := os.ReadFile(in)
	if err != nil {
		return err
	}
	pub, comment, _, _, err := ssh.ParseAuthorizedKey(b)
	if err != nil {
		return fmt.Errorf("%s: %w", in, err)
	}
	if _, isCert := pub.(*ssh.Certificate); isCert {
		return fmt.Errorf("%s: is a certificate, not a public key", in)
	}
	blob, err := ask(sock, name, pub.Marshal(), stderr)
	if err != nil {
		return err
	}
	// The relay verified the certificate. Check again that it is for our key.
	cp, err := ssh.ParsePublicKey(blob)
	if err != nil {
		return fmt.Errorf("the relay returned a bad certificate: %w", err)
	}
	cert, ok := cp.(*ssh.Certificate)
	if !ok || cert.CertType != ssh.UserCert || !bytes.Equal(cert.Key.Marshal(), pub.Marshal()) {
		return errors.New("the relay returned a certificate for another key")
	}
	line := cert.Type() + " " + base64.StdEncoding.EncodeToString(blob)
	if comment != "" {
		line += " " + comment
	}
	return writeFile(out, []byte(line+"\n"))
}

// ask gets the certificate: from one key, or for a list from whichever device
// approves first.
func ask(sock, name string, keyBlob []byte, stderr io.Writer) ([]byte, error) {
	if !strings.Contains(name, ",") {
		return Request(sock, name, keyBlob, Wait)
	}
	signer, blob, err := RequestAny(sock, name, keyBlob, Wait)
	if err == nil {
		fmt.Fprintln(stderr, "se-sign: signed by", signer)
		return blob, nil
	}
	if !errors.Is(err, errNoCertAny) {
		return nil, err
	}
	// An older relay: pick one key, then ask only that key.
	picked, err := Pick(sock, name)
	if err != nil {
		return nil, err
	}
	fmt.Fprintln(stderr, "se-sign: asking", picked)
	return Request(sock, picked, keyBlob, Wait)
}

// writeFile writes b to path with mode 0600 through a temp file and a rename.
func writeFile(path string, b []byte) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".se-sign-cert-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if err := f.Chmod(0o600); err != nil {
		f.Close()
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
