// Command se-sign-git is git's gpg.ssh.program. For "-Y sign" it sends the
// payload file (the one file argument) to the agent with the
// payload@se-sign.evanmroche.com extension, so the phone can show the commit
// and the repo's remote, then runs ssh-keygen with the same arguments. When se-sign.prefer (or
// $SE_SIGN_PREFER) is set, it asks the relay to sign with whichever of those
// keys the owner approves first (sign-any@se-sign.evanmroche.com) and writes the
// signature file itself. A relay without sign-any gets the older pick
// (pick@se-sign.evanmroche.com) and ssh-keygen. Every other mode goes straight to
// ssh-keygen.
package main

import (
	"context"
	"crypto/sha512"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"syscall"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/se-sign/relay/internal/sshwire"
)

const (
	defaultKeygen = "/usr/bin/ssh-keygen"
	extPayload    = "payload@se-sign.evanmroche.com"
	extPick       = "pick@se-sign.evanmroche.com"
	extSignAny    = "sign-any@se-sign.evanmroche.com"
	agentFailure  = 5
	agentExtFail  = 28
	maxPayload    = 1 << 20
	maxRemote     = 512
	maxReply      = 64 << 10
	agentSuccess  = 6
	agentExt      = 27
)

func main() {
	args := os.Args[1:]
	keygen := os.Getenv("SE_SIGN_SSH_KEYGEN")
	if keygen == "" {
		keygen = defaultKeygen
	}
	if isSign(args) {
		ns, file, err := signArgs(args)
		if err != nil {
			fmt.Fprintln(os.Stderr, "se-sign-git:", err)
			os.Exit(1)
		}
		// If the payload does not reach the relay, sign nothing.
		if err := sendPayload(file); err != nil {
			fmt.Fprintln(os.Stderr, "se-sign-git:", err)
			os.Exit(1)
		}
		if pref := preference(); pref != "" {
			switch err := signAny(ns, file, pref); {
			case err == nil:
				os.Exit(0)
			case errors.Is(err, errNoSignAny):
				// An older relay: pick a key, then ssh-keygen.
			default:
				// The request was made and not approved. Do not ask again another way.
				fmt.Fprintln(os.Stderr, "se-sign-git:", err)
				os.Exit(1)
			}
		}
		if tmp := pickKey(args); tmp != "" {
			// The temp key file must go after ssh-keygen ends, so run it as a
			// child, not with exec.
			code := runKeygen(keygen, args)
			os.Remove(tmp)
			os.Exit(code)
		}
	}
	err := syscall.Exec(keygen, append([]string{keygen}, args...), os.Environ())
	fmt.Fprintln(os.Stderr, "se-sign-git: cannot run ssh-keygen:", err)
	os.Exit(1)
}

// runKeygen runs ssh-keygen and returns its exit code.
func runKeygen(keygen string, args []string) int {
	cmd := exec.Command(keygen, args...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	err := cmd.Run()
	var ee *exec.ExitError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &ee) && ee.ExitCode() > 0:
		return ee.ExitCode()
	}
	fmt.Fprintln(os.Stderr, "se-sign-git: cannot run ssh-keygen:", err)
	return 1
}

// preference returns $SE_SIGN_PREFER, else git's se-sign.prefer, else "".
func preference() string {
	if v := strings.TrimSpace(os.Getenv("SE_SIGN_PREFER")); v != "" {
		return v
	}
	out, err := gitConfig("--get", "se-sign.prefer")
	if err != nil {
		return ""
	}
	return strings.TrimSpace(out)
}

// gitConfig runs "git config" with args in the current folder and returns its output.
// "git config" reads config files only: it runs no hooks.
func gitConfig(args ...string) (string, error) {
	git := "/usr/bin/git"
	if _, err := os.Stat(git); err != nil {
		if git, err = exec.LookPath("git"); err != nil {
			return "", err
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, git, append([]string{"config"}, args...)...).Output()
	return string(out), err
}

// remote returns the URL of the repo's remote "origin", or of its only remote, without
// credentials. It returns "" when the repo has no such remote, or git cannot tell.
func remote() string {
	out, err := gitConfig("--null", "--get-regexp", `^remote\..*\.url$`)
	if err != nil {
		return ""
	}
	urls := map[string]string{}
	// With --null, each entry is "key\nvalue\x00".
	for _, entry := range strings.Split(out, "\x00") {
		k, v, ok := strings.Cut(entry, "\n")
		if !ok {
			continue
		}
		name := strings.TrimSuffix(strings.TrimPrefix(k, "remote."), ".url")
		if _, seen := urls[name]; !seen {
			urls[name] = v
		}
	}
	u, ok := urls["origin"]
	if !ok && len(urls) == 1 {
		for _, v := range urls {
			u = v
		}
	}
	return cleanRemote(u)
}

// helperURL matches git's <helper>::<address> form. The helper name has the characters of a
// URL scheme, so ssh://[::1]/r does not match.
var helperURL = regexp.MustCompile(`^[A-Za-z0-9+.-]*::`)

// cleanRemote removes what can hold a secret from a remote URL: the user name and password
// (an HTTPS token often sits there), the query, and the fragment. It returns "" for a value
// that is too long or holds control characters, and for a remote-helper URL
// (<helper>::<address>): only the helper knows where its address holds a secret.
func cleanRemote(u string) string {
	u = strings.TrimSpace(u)
	if u == "" || len(u) > maxRemote || strings.IndexFunc(u, func(r rune) bool { return r < 0x20 || r == 0x7f }) >= 0 {
		return ""
	}
	if helperURL.MatchString(u) {
		return ""
	}
	if strings.Contains(u, "://") {
		p, err := url.Parse(u)
		// Without a host, the user part can sit where url.Parse does not find it.
		if err != nil || p.Opaque != "" || (p.Host == "" && p.Scheme != "file") {
			return ""
		}
		p.User, p.RawQuery, p.ForceQuery, p.Fragment, p.RawFragment = nil, "", false, "", ""
		return p.String()
	}
	// The scp-like form, [user@]host:path. A colon before any slash marks it.
	colon, slash := strings.Index(u, ":"), strings.Index(u, "/")
	if colon > 0 && (slash < 0 || colon < slash) {
		if at := strings.LastIndex(u[:colon], "@"); at >= 0 {
			u = u[at+1:]
		}
	}
	return u
}

// keyArg returns the index of the -f value in args, or -1.
func keyArg(args []string) int {
	for i := 0; i+1 < len(args); i++ {
		if args[i] == "-f" {
			return i + 1
		}
	}
	return -1
}

// pickKey asks the agent for the preferred key. On success it writes the key
// to a private temp file, puts that file in place of the -f value in args,
// and returns its path. On any failure it changes nothing and returns "".
func pickKey(args []string) string {
	pref := preference()
	if pref == "" {
		return ""
	}
	i := keyArg(args)
	if i < 0 {
		return ""
	}
	name, blob, err := askPick(pref)
	if err != nil {
		fmt.Fprintf(os.Stderr, "se-sign-git: no pick (%v), signing with the configured key\n", err)
		return ""
	}
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		fmt.Fprintln(os.Stderr, "se-sign-git: the picked key does not parse, signing with the configured key")
		return ""
	}
	f, err := os.CreateTemp("", ".se-sign-git-key-*")
	if err != nil {
		fmt.Fprintln(os.Stderr, "se-sign-git: cannot write the picked key:", err)
		return ""
	}
	line := strings.TrimSpace(string(ssh.MarshalAuthorizedKey(pub))) + " se-sign-" + name + "\n"
	// CreateTemp makes the file 0600.
	if _, err := f.WriteString(line); err != nil {
		f.Close()
		os.Remove(f.Name())
		return ""
	}
	if err := f.Close(); err != nil {
		os.Remove(f.Name())
		return ""
	}
	args[i] = f.Name()
	return f.Name()
}

// askPick sends pick@se-sign.evanmroche.com and returns the chosen name and blob.
func askPick(pref string) (string, []byte, error) {
	msg := []byte{agentExt}
	msg = sshwire.AppendString(msg, []byte(extPick))
	msg = sshwire.AppendString(msg, []byte(pref))
	reply, err := roundTrip(msg)
	if err != nil {
		return "", nil, err
	}
	if len(reply) == 0 || reply[0] != agentSuccess {
		return "", nil, errors.New("the agent refused the pick")
	}
	r := sshwire.NewReader(reply[1:])
	name := r.String()
	blob := r.String()
	if r.Done() != nil || len(name) == 0 || len(blob) == 0 {
		return "", nil, errors.New("bad pick reply")
	}
	return string(name), blob, nil
}

// roundTrip sends one agent message on a new connection and returns the reply.
func roundTrip(msg []byte) ([]byte, error) { return roundTripWait(msg, 15*time.Second) }

// roundTripWait is roundTrip with its own deadline.
func roundTripWait(msg []byte, wait time.Duration) ([]byte, error) {
	sock := os.Getenv("SSH_AUTH_SOCK")
	if sock == "" {
		return nil, errors.New("SSH_AUTH_SOCK is not set")
	}
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	frame := sshwire.AppendUint32(nil, uint32(len(msg)))
	if _, err := c.Write(append(frame, msg...)); err != nil {
		return nil, err
	}
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		return nil, err
	}
	n := sshwire.NewReader(lb[:]).Uint32()
	if n == 0 || n > maxReply {
		return nil, errors.New("bad agent reply length")
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(c, b); err != nil {
		return nil, err
	}
	return b, nil
}

// isSign reports whether the arguments hold "-Y sign".
func isSign(args []string) bool {
	for i := 0; i+1 < len(args); i++ {
		if args[i] == "-Y" && args[i+1] == "sign" {
			return true
		}
	}
	return false
}

// sendPayload sends the payload and the repo's remote. A relay older than the remote
// refuses the extra field, so a refusal with a remote is tried once more without it.
func sendPayload(path string) error {
	st, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !st.Mode().IsRegular() || st.Size() > maxPayload {
		return errors.New("payload file is not a regular file of at most 1 MiB")
	}
	payload, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if len(payload) > maxPayload {
		return errors.New("payload file is over 1 MiB")
	}
	if r := remote(); r != "" {
		if err := sendPayloadMsg(payload, r); err == nil {
			return nil
		}
	}
	return sendPayloadMsg(payload, "")
}

// sendPayloadMsg sends one payload extension: string payload, then string remote if not "".
func sendPayloadMsg(payload []byte, remote string) error {
	sock := os.Getenv("SSH_AUTH_SOCK")
	if sock == "" {
		return errors.New("SSH_AUTH_SOCK is not set")
	}
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(15 * time.Second))

	msg := []byte{agentExt}
	msg = sshwire.AppendString(msg, []byte(extPayload))
	msg = sshwire.AppendString(msg, payload)
	if remote != "" {
		msg = sshwire.AppendString(msg, []byte(remote))
	}
	frame := sshwire.AppendUint32(nil, uint32(len(msg)))
	if _, err := c.Write(append(frame, msg...)); err != nil {
		return err
	}
	var hdr [5]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil {
		return err
	}
	n := sshwire.NewReader(hdr[:4]).Uint32()
	// Only a one-byte SSH_AGENT_SUCCESS counts.
	if n != 1 || hdr[4] != agentSuccess {
		return errors.New("the agent refused the payload")
	}
	return nil
}

// errNoSignAny means the relay did not take sign-any (an older relay, or nothing it could ask).
var errNoSignAny = errors.New("the relay cannot sign-any")

// signArgs reads the namespace (-n) and the file to sign from "ssh-keygen -Y sign" arguments.
// It takes exactly one file, which is not the key file, so that nothing but the message goes to
// the relay. ssh-keygen itself can also sign stdin or several files.
func signArgs(args []string) (ns, file string, err error) {
	key := ""
	i := 0
	for ; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			i++
			break
		}
		if len(a) < 2 || a[0] != '-' {
			break // ssh-keygen takes no options after the first file
		}
		switch a {
		case "-U", "-q", "-v":
			continue
		case "-Y", "-n", "-f", "-O":
		default:
			return "", "", fmt.Errorf("unknown option %q for -Y sign", a)
		}
		i++
		if i == len(args) {
			return "", "", fmt.Errorf("option %s has no value", a)
		}
		switch a {
		case "-n":
			ns = args[i]
		case "-f":
			key = args[i]
		}
	}
	files := args[min(i, len(args)):]
	switch {
	case ns == "":
		return "", "", errors.New("no -n namespace")
	case len(files) != 1 || files[0] == "-":
		return "", "", errors.New("-Y sign needs exactly one file to sign (stdin does not work)")
	case sameFile(files[0], key):
		return "", "", errors.New("the file to sign is the key file")
	}
	return ns, files[0], nil
}

// sameFile reports whether both paths name the same file.
func sameFile(a, b string) bool {
	if a == b {
		return true
	}
	x, err := os.Stat(a)
	if err != nil {
		return false
	}
	y, err := os.Stat(b)
	return err == nil && os.SameFile(x, y)
}

// signedData is the sshsig blob a key signs: MAGIC, namespace, reserved, hash algorithm, hash
// (PROTOCOL.sshsig). se-sign-git always uses sha512, as ssh-keygen does by default.
func signedData(ns string, msg []byte) []byte {
	sum := sha512.Sum512(msg)
	b := []byte("SSHSIG")
	b = sshwire.AppendString(b, []byte(ns))
	b = sshwire.AppendString(b, nil)
	b = sshwire.AppendString(b, []byte("sha512"))
	return sshwire.AppendString(b, sum[:])
}

// armor builds the "-----BEGIN SSH SIGNATURE-----" file that ssh-keygen -Y sign writes.
func armor(pub, ns, sig []byte) []byte {
	b := []byte("SSHSIG")
	b = sshwire.AppendUint32(b, 1)
	b = sshwire.AppendString(b, pub)
	b = sshwire.AppendString(b, ns)
	b = sshwire.AppendString(b, nil)
	b = sshwire.AppendString(b, []byte("sha512"))
	b = sshwire.AppendString(b, sig)
	enc := base64.StdEncoding.EncodeToString(b)
	var out strings.Builder
	out.WriteString("-----BEGIN SSH SIGNATURE-----\n")
	for len(enc) > 70 {
		out.WriteString(enc[:70] + "\n")
		enc = enc[70:]
	}
	out.WriteString(enc + "\n-----END SSH SIGNATURE-----\n")
	return []byte(out.String())
}

// signAny asks the relay to sign with the first of the preferred keys that the owner
// approves, checks the signature, and writes it where ssh-keygen would: FILE.sig.
func signAny(ns, file, pref string) error {
	msg, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	data := signedData(ns, msg)
	req := []byte{agentExt}
	req = sshwire.AppendString(req, []byte(extSignAny))
	req = sshwire.AppendString(req, []byte(pref))
	req = sshwire.AppendString(req, data)
	req = sshwire.AppendUint32(req, 0)
	// The relay answers after timeout_seconds at the latest, which is at most 70.
	reply, err := roundTripWait(req, 90*time.Second)
	if err != nil {
		return err
	}
	switch {
	case len(reply) == 1 && reply[0] == agentFailure:
		return errNoSignAny
	case len(reply) == 1 && reply[0] == agentExtFail:
		return errors.New("not approved (denied, expired, or failed)")
	case len(reply) == 0 || reply[0] != agentSuccess:
		return errors.New("bad sign-any reply")
	}
	r := sshwire.NewReader(reply[1:])
	name, blob, sig := r.String(), r.String(), r.String()
	if r.Done() != nil || len(name) == 0 {
		return errors.New("bad sign-any reply")
	}
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		return errors.New("the signing key does not parse")
	}
	sr := sshwire.NewReader(sig)
	format, sb := sr.String(), sr.String()
	if sr.Done() != nil || pub.Verify(data, &ssh.Signature{Format: string(format), Blob: sb}) != nil {
		return errors.New("the signature does not verify")
	}
	out, err := os.OpenFile(file+".sig", os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := out.Write(armor(blob, []byte(ns), sig)); err != nil {
		out.Close()
		return err
	}
	if err := out.Close(); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "Signed with %s through SE Sign\n", name)
	return nil
}
