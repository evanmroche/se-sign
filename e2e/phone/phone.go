// Package phone plays the phone for the end to end test on Linux. It is test code: its keys are
// software keys in memory. It follows docs/design.md on its own and shares no code with the
// relay, so a change on one side of the contract fails the test.
package phone

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// Relay is a paired relay: its name, the URL to reach it, and its pinned key.
type Relay struct {
	Name string
	URL  string
	Key  ed25519.PublicKey
}

// RK is the relay ID.
func (r Relay) RK() string {
	sum := sha256.Sum256(r.Key)
	return hex.EncodeToString(sum[:8])
}

// ParseLink reads the link that `agent-sign pair` prints, and returns the relay and the one-time code.
func ParseLink(link string) (Relay, string, error) {
	u, err := url.Parse(link)
	if err != nil {
		return Relay{}, "", err
	}
	q := u.Query()
	key, err := base64.RawURLEncoding.DecodeString(q.Get("key"))
	if err != nil || len(key) != ed25519.PublicKeySize || u.Scheme != "agentsign" || u.Host != "pair" || q.Get("v") != "1" {
		return Relay{}, "", fmt.Errorf("bad pairing link %q", link)
	}
	return Relay{Name: q.Get("name"), URL: q.Get("url"), Key: key}, q.Get("code"), nil
}

// Phone holds the transport key and the signing keys, by name.
type Phone struct {
	Relay     Relay
	Transport *ecdsa.PrivateKey
	Keys      map[string]*ecdsa.PrivateKey
	NotifyKey []byte // seals the pushes of the relay
}

// Version is what the phone says it runs, in each call.
const Version = "1.0.0-e2e+dev"

// Protocol is the version of the contract that this phone knows.
const Protocol = 1

// New makes a phone with a login key, a git key, and a certificate key.
func New() (*Phone, error) {
	p := &Phone{Keys: map[string]*ecdsa.PrivateKey{}, NotifyKey: make([]byte, 32)}
	rand.Read(p.NotifyKey)
	var err error
	if p.Transport, err = NewKey(); err != nil {
		return nil, err
	}
	for _, name := range []string{"login", "git", "ssh-ca"} {
		if p.Keys[name], err = NewKey(); err != nil {
			return nil, err
		}
	}
	return p, nil
}

// NewKey makes a P-256 key.
func NewKey() (*ecdsa.PrivateKey, error) {
	return ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
}

// Public returns the SSH public key of the named key.
func (p *Phone) Public(name string) ssh.PublicKey {
	pub, err := ssh.NewPublicKey(&p.Keys[name].PublicKey)
	if err != nil {
		panic(err) // a P-256 key always converts
	}
	return pub
}

// Line returns the authorized_keys line of the named key.
func (p *Phone) Line(name string) string {
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(p.Public(name)))) + " iphone-agent-sign-" + name
}

// Lines returns the key set that pairing and POST /v1/keys send.
func (p *Phone) Lines() map[string]string {
	m := map[string]string{}
	for name := range p.Keys {
		m[name] = p.Line(name)
	}
	return m
}

// AuthText returns the bytes that the transport key signs for one call.
func AuthText(rk, method, path, ts, nonce, version string, body []byte) []byte {
	sum := sha256.Sum256(body)
	return []byte(strings.Join([]string{"agent-sign-phone-v1", rk, method, path, ts, nonce, version, hex.EncodeToString(sum[:])}, "\n"))
}

// Header signs one call.
func (p *Phone) Header(method, path string, body []byte) (http.Header, error) {
	n := make([]byte, 16)
	rand.Read(n)
	nonce := base64.RawURLEncoding.EncodeToString(n)
	ts := strconv.FormatInt(time.Now().Unix(), 10)
	sum := sha256.Sum256(AuthText(p.Relay.RK(), method, path, ts, nonce, Version, body))
	der, err := ecdsa.SignASN1(rand.Reader, p.Transport, sum[:])
	if err != nil {
		return nil, err
	}
	h := http.Header{}
	h.Set("Agent-Sign-Time", ts)
	h.Set("Agent-Sign-Nonce", nonce)
	h.Set("Agent-Sign-Version", Version)
	h.Set("Agent-Sign-Auth", base64.StdEncoding.EncodeToString(der))
	return h, nil
}

var client = &http.Client{Timeout: 15 * time.Second}

// Send makes one HTTP call. It drops a response that the pinned relay key did not sign.
func (p *Phone) Send(method, path string, body []byte, h http.Header) (int, []byte, error) {
	req, err := http.NewRequest(method, p.Relay.URL+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	for k, v := range h {
		req.Header[k] = v
	}
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return 0, nil, err
	}
	sig, err := base64.StdEncoding.DecodeString(resp.Header.Get("Agent-Sign-Signature"))
	if err != nil || !ed25519.Verify(p.Relay.Key, []byte("agent-sign-relay-v1\n"+path+"\n"+string(b)), sig) {
		return 0, nil, fmt.Errorf("%s %s: the relay key did not sign the response (HTTP %d)", method, path, resp.StatusCode)
	}
	return resp.StatusCode, b, nil
}

// Do makes one signed call.
func (p *Phone) Do(method, path string, body []byte) (int, []byte, error) {
	h, err := p.Header(method, path, body)
	if err != nil {
		return 0, nil, err
	}
	return p.Send(method, path, body, h)
}

// call makes one signed call that must succeed, and decodes the answer into out.
func (p *Phone) call(method, path string, in, out any) error {
	var body []byte
	if in != nil {
		var err error
		if body, err = json.Marshal(in); err != nil {
			return err
		}
	}
	status, b, err := p.Do(method, path, body)
	if err != nil {
		return err
	}
	return decode(method+" "+path, status, b, out)
}

// decode accepts a 2xx answer with no "error" key only.
func decode(what string, status int, b []byte, out any) error {
	var e struct {
		Error *string `json:"error"`
	}
	if err := json.Unmarshal(b, &e); err != nil {
		return fmt.Errorf("%s: HTTP %d: %w", what, status, err)
	}
	if status/100 != 2 || e.Error != nil {
		return fmt.Errorf("%s: HTTP %d %s", what, status, b)
	}
	return json.Unmarshal(b, out)
}

// Pair sends the pairing call with the one-time code.
func (p *Phone) Pair(code, device string) error {
	point, err := p.Transport.PublicKey.Bytes()
	if err != nil {
		return err
	}
	body, err := json.Marshal(map[string]any{
		"code": code, "device": device, "apns_token": "", "apns_env": "development",
		"transport_key": base64.StdEncoding.EncodeToString(point), "keys": p.Lines(),
	})
	if err != nil {
		return err
	}
	status, b, err := p.Send("POST", "/v1/pair", body, nil)
	if err != nil {
		return err
	}
	var r struct {
		Relay, RK string
		Body      string `json:"body_sha256"`
		Protocol  int
	}
	if err := decode("POST /v1/pair", status, b, &r); err != nil {
		return err
	}
	if r.Relay != p.Relay.Name || r.RK != p.Relay.RK() {
		return fmt.Errorf("paired with %s %s, want %s %s", r.Relay, r.RK, p.Relay.Name, p.Relay.RK())
	}
	if r.Protocol != Protocol {
		return fmt.Errorf("the relay speaks protocol %d, want %d", r.Protocol, Protocol)
	}
	if sum := sha256.Sum256(body); r.Body != hex.EncodeToString(sum[:]) {
		return errors.New("the relay took another pairing than this phone sent")
	}
	return nil
}

// Push is how the relay sends banners to this phone.
type Push struct{ Mode, Topic, State, Error string }

// App is what the phone says about its build.
type App struct {
	Channel string `json:"channel"`
	Build   string `json:"build"`
	Ends    int64  `json:"ends"`
}

// Banners asks for direct pushes to token, sealed with the phone's notification key.
func (p *Phone) Banners(token, env string, app App) error {
	return p.call("POST", "/v1/token", map[string]any{"apns_token": token, "apns_env": env, "notify_key": p.NotifyKey, "app": app}, &struct{}{})
}

// Pushed is what a push says after the phone opened it.
type Pushed struct {
	V   int
	Op  string // "new", or "end" when the request has ended
	RID string
	RK  string
	Exp int64
}

// OpenPush opens the body of a push from the phone's relay.
func (p *Phone) OpenPush(body string) (Pushed, error) {
	var m Pushed
	var push struct{ B []byte }
	if err := json.Unmarshal([]byte(body), &push); err != nil {
		return m, err
	}
	if len(push.B) != 12+128+16 {
		return m, fmt.Errorf("a blob of %d bytes, want 156", len(push.B))
	}
	block, err := aes.NewCipher(p.NotifyKey)
	if err != nil {
		return m, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return m, err
	}
	text, err := gcm.Open(nil, push.B[:12], push.B[12:], []byte("agent-sign-push-blob-v1"))
	if err != nil {
		return m, err
	}
	if err := json.Unmarshal(text, &m); err != nil {
		return m, err
	}
	if m.V != 1 || m.RK != p.Relay.RK() {
		return m, fmt.Errorf("the push says %s", text)
	}
	return m, nil
}

// Status is the answer of GET /v1/status and POST /v1/update.
type Status struct {
	Version  string
	Commit   string
	OS       string
	Started  int64
	Protocol int
	Update   struct {
		Mode, State, Target, Error string
		Checked                    int64
	}
	Devices []struct {
		Device, Version string
		Seen            int64
		App
	}
	Push Push
}

// Status asks the relay for its version, its updater, and its devices.
func (p *Phone) Status() (Status, error) {
	var r Status
	err := p.call("GET", "/v1/status", nil, &r)
	return r, err
}

// Update asks the relay to check for an update now.
func (p *Phone) Update() (Status, error) {
	var r Status
	err := p.call("POST", "/v1/update", nil, &r)
	return r, err
}

// Request is the part of the Request object that the phone checks.
type Request struct {
	ID        string
	Relay     string
	RK        string
	State     string
	Expires   int64
	Key       string
	Device    string
	PublicKey []byte `json:"public_key"`
	Data      []byte
	Caller    struct {
		UID     uint32
		User    string
		Cmdline string
		Cwd     string
	}
	Binds []struct {
		HostKey    []byte `json:"host_key"`
		SessionID  []byte `json:"session_id"`
		Signature  []byte
		Forwarding bool
	}
	Payload []byte
	Result  string
	Remote  string
	Objects []byte
}

// Pending returns the pending requests, oldest first.
func (p *Phone) Pending() ([]Request, error) {
	var r struct{ Requests []Request }
	err := p.call("GET", "/v1/requests", nil, &r)
	return r.Requests, err
}

// Get returns one request in any state.
func (p *Phone) Get(id string) (Request, error) {
	var r Request
	err := p.call("GET", "/v1/requests/"+id, nil, &r)
	return r, err
}

// Approve answers a request with a signature or certificate blob.
func (p *Phone) Approve(id string, blob []byte) error {
	return p.answer(id, map[string]any{"approve": true, "signature": blob}, "approved")
}

// Deny answers a request with a denial.
func (p *Phone) Deny(id string) error {
	return p.answer(id, map[string]any{"approve": false}, "denied")
}

func (p *Phone) answer(id string, body any, want string) error {
	var r Request
	if err := p.call("POST", "/v1/requests/"+id+"/answer", body, &r); err != nil {
		return err
	}
	if r.ID != id || r.State != want {
		return fmt.Errorf("answered %s: the relay returned %s in state %q, want %q", id, r.ID, r.State, want)
	}
	return nil
}

// signer returns the key that r asks for, after the checks that every request needs.
func (p *Phone) signer(r Request, name string) (ssh.Signer, error) {
	switch {
	case r.RK != p.Relay.RK() || r.Relay != p.Relay.Name:
		return nil, errors.New("the request is from another relay")
	case r.Key != name:
		return nil, fmt.Errorf("the request asks for key %q, want %q", r.Key, name)
	case !bytes.Equal(r.PublicKey, p.Public(name).Marshal()):
		return nil, errors.New("public_key is not the phone's key")
	case r.State != "pending" || r.Expires <= time.Now().Unix():
		return nil, fmt.Errorf("the request is %s and expires at %d", r.State, r.Expires)
	}
	return ssh.NewSignerFromKey(p.Keys[name])
}

func sign(s ssh.Signer, data []byte) ([]byte, error) {
	sig, err := s.Sign(rand.Reader, data)
	if err != nil {
		return nil, err
	}
	return ssh.Marshal(sig), nil
}

// SignLogin checks an SSH login request, and returns the signature with the user and the
// host key that it is for.
func (p *Phone) SignLogin(r Request) (sig []byte, user string, host ssh.PublicKey, err error) {
	s, err := p.signer(r, "login")
	if err != nil {
		return nil, "", nil, err
	}
	var d struct {
		SessionID             []byte
		Msg                   byte
		User, Service, Method string
		HasSig                bool
		Algorithm             string
		Key                   []byte
		Rest                  []byte `ssh:"rest"`
	}
	if err := ssh.Unmarshal(r.Data, &d); err != nil {
		return nil, "", nil, fmt.Errorf("not a login request: %w", err)
	}
	if d.Msg != 50 || !d.HasSig || d.Service != "ssh-connection" || d.Algorithm != ssh.KeyAlgoECDSA256 || !bytes.Equal(d.Key, r.PublicKey) {
		return nil, "", nil, errors.New("not a login request for this key")
	}
	if len(r.Binds) == 0 {
		return nil, "", nil, errors.New("no session bind")
	}
	bind := r.Binds[len(r.Binds)-1]
	if bind.Forwarding || !bytes.Equal(bind.SessionID, d.SessionID) {
		return nil, "", nil, errors.New("the session bind is for another session")
	}
	switch d.Method {
	case "publickey":
		if len(d.Rest) != 0 {
			return nil, "", nil, errors.New("trailing data")
		}
	case "publickey-hostbound-v00@openssh.com":
		var h struct{ HostKey []byte }
		if err := ssh.Unmarshal(d.Rest, &h); err != nil || !bytes.Equal(h.HostKey, bind.HostKey) {
			return nil, "", nil, errors.New("the login is bound to another host key")
		}
	default:
		return nil, "", nil, fmt.Errorf("unknown method %q", d.Method)
	}
	if host, err = ssh.ParsePublicKey(bind.HostKey); err != nil {
		return nil, "", nil, err
	}
	var hs ssh.Signature
	if err := ssh.Unmarshal(bind.Signature, &hs); err != nil {
		return nil, "", nil, err
	}
	if err := host.Verify(bind.SessionID, &hs); err != nil {
		return nil, "", nil, fmt.Errorf("session bind: %w", err)
	}
	sig, err = sign(s, r.Data)
	return sig, d.User, host, err
}

// SignGit checks that a git signature request hashes the payload it shows, and signs it.
func (p *Phone) SignGit(r Request) ([]byte, error) {
	s, err := p.signer(r, "git")
	if err != nil {
		return nil, err
	}
	var d struct {
		Namespace, Reserved, HashAlgorithm string
		Hash                               []byte
	}
	rest, ok := bytes.CutPrefix(r.Data, []byte("SSHSIG"))
	if !ok || ssh.Unmarshal(rest, &d) != nil || d.Namespace != "git" || d.HashAlgorithm != "sha512" {
		return nil, errors.New("not a git signature request")
	}
	if sum := sha512.Sum512(r.Payload); !bytes.Equal(sum[:], d.Hash) {
		return nil, errors.New("the payload does not match the hash")
	}
	return sign(s, r.Data)
}

// SignCert builds and signs the SSH user certificate that a request asks for. It ends after
// life. With once, it is a one-time certificate.
func (p *Phone) SignCert(r Request, life time.Duration, once bool) (blob []byte, until int64, err error) {
	s, err := p.signer(r, "ssh-ca")
	if err != nil {
		return nil, 0, err
	}
	pub, err := ssh.ParsePublicKey(r.Data)
	if err != nil {
		return nil, 0, err
	}
	now := time.Now()
	until = now.Add(life).Unix()
	id := fmt.Sprintf("agent-sign %s req=%s until=%d", p.Relay.Name, r.ID, until)
	if once {
		id += " once"
	}
	serial := make([]byte, 8)
	rand.Read(serial)
	cert := &ssh.Certificate{
		Key:             pub,
		Serial:          binary.BigEndian.Uint64(serial),
		CertType:        ssh.UserCert,
		KeyId:           id,
		ValidPrincipals: []string{"agent-sign-" + p.Relay.Name},
		ValidAfter:      uint64(now.Unix() - 60),
		ValidBefore:     uint64(until),
		Permissions:     ssh.Permissions{Extensions: map[string]string{"permit-pty": ""}},
	}
	// SignCert fills the nonce and the signature key.
	if err := cert.SignCert(rand.Reader, s); err != nil {
		return nil, 0, err
	}
	return cert.Marshal(), until, nil
}
