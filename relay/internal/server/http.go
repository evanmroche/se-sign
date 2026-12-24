package server

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// protocol is the version of this contract. A part that meets a higher number asks for an update.
const protocol = 1

// maxBody caps every request body from the phone.
const maxBody = 64 << 10

type errorBody struct {
	Error string `json:"error"`
	// Time is the relay's clock. Only the refusal for a wrong clock sets it.
	Time int64 `json:"time,omitempty"`
	// Protocol is set in "unauthorized" only: an older app then asks for its update.
	Protocol int `json:"protocol,omitempty"`
}

var unauthorized = errorBody{Error: "unauthorized", Protocol: protocol}

// Handler returns the phone's HTTP API. Every response is JSON. Every response
// for a known path is signed.
func (s *Server) Handler() http.Handler { return http.HandlerFunc(s.serveHTTP) }

// writeJSON signs and sends a response. The signature covers
// "agent-sign-relay-v1\n" + path + "\n" + body. Never call it with s.mu held: the
// write lasts as long as the client takes to read.
func (s *Server) writeJSON(w http.ResponseWriter, path string, status int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		status = http.StatusInternalServerError
		body = []byte(`{"error":"internal error"}`)
	}
	msg := make([]byte, 0, len(body)+len(path)+20)
	msg = append(msg, "agent-sign-relay-v1\n"...)
	msg = append(msg, path...)
	msg = append(msg, '\n')
	msg = append(msg, body...)
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Cache-Control", "no-store")
	h.Set("Agent-Sign-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(s.key, msg)))
	w.WriteHeader(status)
	w.Write(body)
}

func (s *Server) fail(w http.ResponseWriter, path string, status int, text string) {
	s.writeJSON(w, path, status, errorBody{Error: text})
}

// knownPath reports whether the API has this path. The relay signs the path with
// each response, so it must never sign one that a caller made up: a line break in
// it would move the border between path and body.
func knownPath(path string) bool {
	switch path {
	case "/v1/pair", "/v1/token", "/v1/keys", "/v1/presence", "/v1/device", "/v1/requests", "/v1/status", "/v1/update":
		return true
	}
	rest, ok := strings.CutPrefix(path, "/v1/requests/")
	return ok && validID(strings.TrimSuffix(rest, "/answer"))
}

// allowed enforces allow_from. An empty list allows any source.
func (s *Server) allowed(remote string) bool {
	if len(s.allow) == 0 {
		return true
	}
	host, _, err := net.SplitHostPort(remote)
	if err != nil {
		return false
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	for _, a := range s.allow {
		if a.Equal(ip) {
			return true
		}
	}
	return false
}

func (s *Server) serveHTTP(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	if !knownPath(path) {
		// This answer has no signature.
		s.logRefusal(r, "unknown path")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		io.WriteString(w, `{"error":"not found"}`)
		return
	}
	if !s.allowed(r.RemoteAddr) {
		s.logRefusal(r, "source address not in allow_from")
		s.fail(w, path, http.StatusForbidden, "source address not allowed")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBody))
	if err != nil {
		s.fail(w, path, http.StatusRequestEntityTooLarge, "body too large")
		return
	}
	s.Sweep()

	method := func(m string) bool {
		if r.Method != m {
			s.fail(w, path, http.StatusMethodNotAllowed, "method not allowed")
			return false
		}
		return true
	}
	// from names the device whose transport key signed the call.
	var from phoneCall
	auth := func() bool {
		var why string
		if from, why = s.authPhone(r, body); why == "" {
			return true
		}
		s.logRefusal(r, why)
		if why == refusedClock {
			// The device proved who it is, so tell it the cause.
			s.writeJSON(w, path, http.StatusUnauthorized, errorBody{
				Error: "unauthorized: the clocks of this device and the relay differ by more than 2 minutes",
				Time:  s.Now().Unix(),
			})
			return false
		}
		s.writeJSON(w, path, http.StatusUnauthorized, unauthorized)
		return false
	}

	switch {
	case path == "/v1/pair":
		if method(http.MethodPost) {
			s.handlePair(w, r, path, body)
		}
	case path == "/v1/token":
		if method(http.MethodPost) && auth() {
			s.handleToken(w, path, from, body)
		}
	case path == "/v1/keys":
		if method(http.MethodPost) && auth() {
			s.handleKeys(w, path, from, body)
		}
	case path == "/v1/presence":
		if method(http.MethodPost) && auth() {
			s.handlePresence(w, path, from.dev, body)
		}
	case path == "/v1/device":
		if method(http.MethodDelete) && auth() {
			s.handleRemove(w, path, from, body)
		}
	case path == "/v1/status":
		if method(http.MethodGet) && auth() {
			s.writeJSON(w, path, http.StatusOK, s.status(from.dev))
		}
	case path == "/v1/update":
		if method(http.MethodPost) && auth() {
			s.handleUpdate(w, path, from.dev, body)
		}
	case path == "/v1/requests":
		if method(http.MethodGet) && auth() {
			s.mu.Lock()
			list := s.pendingLocked(from.dev)
			s.mu.Unlock()
			s.writeJSON(w, path, http.StatusOK, map[string][]Request{"requests": list})
		}
	case strings.HasPrefix(path, "/v1/requests/"):
		rest := strings.TrimPrefix(path, "/v1/requests/")
		if id, ok := strings.CutSuffix(rest, "/answer"); ok && validID(id) {
			if method(http.MethodPost) && auth() {
				s.handleAnswer(w, path, from.dev, id, body)
			}
			return
		}
		if method(http.MethodGet) && auth() {
			s.mu.Lock()
			req, ok := s.reqs[rest]
			// Another device's request does not exist for this one.
			ok = ok && req.ownedBy(from.dev)
			var out Request
			if ok {
				out = req.Request
			}
			s.mu.Unlock()
			if !ok {
				s.fail(w, path, http.StatusNotFound, "not found")
				return
			}
			s.writeJSON(w, path, http.StatusOK, out)
		}
	}
}

// validID accepts only the b64url form of 16 bytes. The decoder skips line
// breaks, so the length counts too.
func validID(id string) bool {
	b, err := base64.RawURLEncoding.Strict().DecodeString(id)
	return err == nil && len(b) == 16 && len(id) == 22
}

// phoneCall is a phone call that passed authPhone.
type phoneCall struct {
	dev     *Device
	nonce   [16]byte
	time    int64
	version string // what the device says it runs. For display only.
}

// Why authPhone refuses a call. The texts go to the journal.
const (
	refusedHeaders = "missing or bad auth headers"
	refusedSig     = "no paired device made the signature"
	refusedClock   = "clock differs by more than 120 seconds"
	refusedNonce   = "nonce used before"
)

// versionRE is "<release>+<commit>", the program that makes a call. A build that names no commit
// has "dev" in its place.
var versionRE = regexp.MustCompile(`^[A-Za-z0-9.+-]+\+([0-9a-f]{40}|dev)$`)

const maxVersion = 80

// phoneMessage is the text a device signs for a call. It names the relay, so
// that one relay cannot send a call on to another.
func (s *Server) phoneMessage(method, path, ts, nonce, version string, body []byte) []byte {
	sum := sha256.Sum256(body)
	return []byte(strings.Join([]string{"agent-sign-phone-v1", s.rk, method, path, ts, nonce, version, hex.EncodeToString(sum[:])}, "\n"))
}

// authPhone checks the phone's four headers and returns the device whose
// transport key made the signature. On a refusal it returns the reason. It
// enforces the signature, the 120-second clock window, and single use of each nonce.
func (s *Server) authPhone(r *http.Request, body []byte) (phoneCall, string) {
	var call phoneCall
	ts := r.Header.Get("Agent-Sign-Time")
	nonce := r.Header.Get("Agent-Sign-Nonce")
	if !allDigits(ts) {
		return call, refusedHeaders
	}
	t, err := strconv.ParseInt(ts, 10, 64)
	if err != nil {
		return call, refusedHeaders
	}
	nb, err := base64.RawURLEncoding.Strict().DecodeString(nonce)
	if err != nil || len(nb) != 16 {
		return call, refusedHeaders
	}
	der, err := base64.StdEncoding.DecodeString(r.Header.Get("Agent-Sign-Auth"))
	if err != nil || len(der) == 0 {
		return call, refusedHeaders
	}
	version := r.Header.Get("Agent-Sign-Version")
	if len(version) > maxVersion || !versionRE.MatchString(version) {
		return call, refusedHeaders
	}
	call.nonce, call.time, call.version = [16]byte(nb), t, version
	s.mu.Lock()
	ds := s.devices
	s.mu.Unlock()
	// The headers name no device, so try the key of each one (at most 4).
	sum := sha256.Sum256(s.phoneMessage(r.Method, r.URL.Path, ts, nonce, call.version, body))
	i := slices.IndexFunc(ds, func(d *Device) bool { return ecdsa.VerifyASN1(d.transport, sum[:], der) })
	if i < 0 {
		return call, refusedSig
	}
	now := s.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	why := ""
	call.dev, why = s.admitLocked(ds[i], call, now)
	return call, why
}

// admitLocked accepts a call whose signature verified with dev's transport key.
// It returns the current entry of the device, or why it refuses the call.
func (s *Server) admitLocked(dev *Device, call phoneCall, now time.Time) (*Device, string) {
	// The device may have changed or gone while we checked.
	cur := s.currentDeviceLocked(dev.tkRaw)
	if cur == nil {
		return nil, refusedSig
	}
	if d := now.Unix() - call.time; d > clockSkew || d < -clockSkew {
		return nil, refusedClock
	}
	// A nonce works once in its keep time.
	if _, seen := s.nonces[call.nonce]; seen {
		return nil, refusedNonce
	}
	s.nonces[call.nonce] = now.Add(nonceKeep)
	*cur.lastCall = now.Unix()
	if cur.Version != call.version {
		nd := *cur
		nd.Version, nd.Seen = call.version, now.Unix()
		next := s.swappedLocked(cur, &nd)
		s.applyLocked(next)
		s.publishLocked(next, cur, &nd)
		cur = &nd
	}
	return cur, ""
}

func allDigits(s string) bool {
	for _, c := range []byte(s) {
		if c < '0' || c > '9' {
			return false
		}
	}
	return len(s) > 0 && len(s) < 19
}

func strictJSON(body []byte, v any) error {
	dec := json.NewDecoder(bytes.NewReader(body))
	if err := dec.Decode(v); err != nil {
		return err
	}
	if dec.More() {
		return errors.New("trailing data")
	}
	return nil
}

type pairBody struct {
	Code         string            `json:"code"`
	Device       string            `json:"device"`
	APNsToken    string            `json:"apns_token"`
	APNsEnv      string            `json:"apns_env"`
	TransportKey string            `json:"transport_key"`
	Keys         map[string]string `json:"keys"`
}

// handlePair adds a device. The one-time code is the only authentication.
// The new device replaces every device with the same transport key or a key
// blob in common. A device name, key name, or blob held by a device it does not
// replace, or a fifth device, is refused with 409.
func (s *Server) handlePair(w http.ResponseWriter, r *http.Request, path string, body []byte) {
	var b pairBody
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	code, err := base64.RawURLEncoding.Strict().DecodeString(b.Code)
	if err != nil || len(code) != 16 {
		s.logRefusal(r, "bad pairing code")
		s.fail(w, path, http.StatusUnauthorized, "bad pairing code")
		return
	}
	now := s.Now()
	nd := &Device{
		Device:       b.Device,
		APNsToken:    b.APNsToken,
		APNsEnv:      b.APNsEnv,
		TransportKey: b.TransportKey,
		Keys:         b.Keys,
		Paired:       now.Unix(),
		Relay:        s.cfg.Name,
	}
	if err := nd.checkNew(); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	s.mu.Lock()
	// The code must match, be under 10 minutes old, and not used yet.
	if s.code == nil || !now.Round(0).Before(s.codeExp) || subtle.ConstantTimeCompare(s.code, code) != 1 {
		s.mu.Unlock()
		s.logRefusal(r, "bad pairing code")
		s.fail(w, path, http.StatusUnauthorized, "bad pairing code")
		return
	}
	var keep, gone []*Device
	why := ""
	for _, d := range s.devices {
		if nd.replaces(d) {
			gone = append(gone, d)
			if bytes.Equal(d.tkRaw, nd.tkRaw) {
				nd.Calls = d.Calls // the same transport key signed them
			}
			continue
		}
		if why == "" && nd.Device == d.Device {
			why = "device name " + nd.Device + " is taken by another device. Unpair it first, or pair under another name."
		}
		if why == "" {
			why = nd.collides(d)
		}
		keep = append(keep, d)
	}
	if why == "" && len(keep) >= maxDevices {
		why = "the relay holds 4 devices already"
	}
	// A refusal leaves the code usable, so the user can unpair and retry.
	if why != "" {
		s.mu.Unlock()
		s.Log.Printf("pair refused: device=%q: %s", nd.Device, why)
		s.fail(w, path, http.StatusConflict, why)
		return
	}
	next := append(keep, nd)
	if err := s.saveLocked(next); err != nil {
		s.mu.Unlock()
		s.Log.Printf("pair: save: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "cannot save the pairing")
		return
	}
	s.code = nil
	s.devices = next
	for _, d := range gone {
		s.failDeviceLocked(d, "pairing changed")
		delete(s.pushes, d.Device)
	}
	s.prunePresenceLocked()
	push := s.pushInfoLocked(nd)
	s.mu.Unlock()
	s.Log.Printf("paired device=%q env=%s replaced=%d devices=%d", nd.Device, nd.APNsEnv, len(gone), len(next))
	// The signed answer names the exact body the relay took, with its one-time code. The device
	// compares it with the body it sent, so a proxy cannot change a key on the way.
	sum := sha256.Sum256(body)
	s.writeJSON(w, path, http.StatusOK, map[string]any{"relay": s.cfg.Name, "rk": s.rk, "body_sha256": hex.EncodeToString(sum[:]), "protocol": protocol, "push": push})
}

// tokenBody is how a device wants its banners. No token: it wants none. No notification key: its
// app is from before the sealed push.
type tokenBody struct {
	APNsToken string          `json:"apns_token"`
	APNsEnv   string          `json:"apns_env"`
	NotifyKey string          `json:"notify_key"`
	App       json.RawMessage `json:"app"`
	notifyKey []byte
	app       *AppReport // nil: nothing new
}

// handleToken updates the push token of the device that signed the call.
func (s *Server) handleToken(w http.ResponseWriter, path string, from phoneCall, body []byte) {
	var b tokenBody
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	if err := checkAPNs(b.APNsToken, b.APNsEnv); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	var err error
	if b.notifyKey, err = parseNotifyKey(b.NotifyKey); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	if b.app, err = parseAppReport(b.App); err != nil {
		// Only the version pages use the report. A later app must not lose its banners over it.
		s.Log.Printf("token: device=%q: %v. Its report is left out", from.dev.Device, err)
	}
	// An app from before the sealed push sends its token to every relay, and shows a refusal.
	if s.cfg.APNs == nil && b.APNsToken != "" && b.NotifyKey != "" {
		s.fail(w, path, http.StatusConflict, "this relay sends no banners: its config has no apns block")
		return
	}
	status, v := s.setToken(from, b)
	s.writeJSON(w, path, status, v)
}

// setToken saves the token and returns the answer.
func (s *Server) setToken(from phoneCall, b tokenBody) (int, any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur := s.currentDeviceLocked(from.dev.tkRaw)
	if cur == nil {
		return http.StatusUnauthorized, unauthorized
	}
	nd := *cur
	nd.APNsToken, nd.APNsEnv, nd.NoBanners = b.APNsToken, b.APNsEnv, b.APNsToken == ""
	nd.NotifyKey, nd.notifyKey = b.NotifyKey, b.notifyKey
	if b.app != nil {
		nd.App = b.app
	}
	changed := b.APNsToken != cur.APNsToken || b.APNsEnv != cur.APNsEnv || nd.NoBanners != cur.NoBanners
	if changed {
		nd.PushOff = nil
	}
	nd.addCall(from.nonce, from.time, s.Now())
	next := s.swappedLocked(cur, &nd)
	if err := s.saveLocked(next); err != nil {
		s.Log.Printf("token: save: %v", err)
		return http.StatusInternalServerError, errorBody{Error: "cannot save the token"}
	}
	s.publishLocked(next, cur, &nd)
	if changed {
		// The last result was about the old token.
		delete(s.pushes, nd.Device)
	}
	return http.StatusOK, map[string]bool{"ok": true}
}

// handleRemove unpairs the device that signed the call. Unlike agent-sign unpair, it
// keeps a new pairing code: the owner may pair the device again at once.
func (s *Server) handleRemove(w http.ResponseWriter, path string, from phoneCall, body []byte) {
	if len(body) != 0 {
		s.fail(w, path, http.StatusBadRequest, "the body must be empty")
		return
	}
	s.mu.Lock()
	cur := s.currentDeviceLocked(from.dev.tkRaw)
	var err error
	if cur != nil {
		err = s.removeLocked([]*Device{cur})
		s.Log.Printf("device=%q unpaired itself", cur.Device)
	}
	s.mu.Unlock()
	switch {
	case cur == nil:
		s.writeJSON(w, path, http.StatusUnauthorized, unauthorized)
	case err != nil:
		s.fail(w, path, http.StatusInternalServerError, "the relay blocks this device now, but could not save that")
	default:
		s.writeJSON(w, path, http.StatusOK, map[string]bool{"ok": true})
	}
}

// handleKeys replaces the whole key set of the device that signed the call.
// The new set follows the pairing rules, and no key name or blob may be held
// by another device. Pending requests of the device whose key is gone or
// changed fail with "key removed".
func (s *Server) handleKeys(w http.ResponseWriter, path string, from phoneCall, body []byte) {
	var b struct {
		Keys map[string]string `json:"keys"`
	}
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	// A published Device never changes, so work on a copy.
	parsed := *from.dev
	parsed.Keys = b.Keys
	if err := parsed.checkNew(); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	status, v := s.setKeys(from, &parsed)
	s.writeJSON(w, path, status, v)
}

// setKeys saves the keys of parsed as the keys of the calling device, and
// returns the answer.
func (s *Server) setKeys(from phoneCall, parsed *Device) (int, any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur := s.currentDeviceLocked(from.dev.tkRaw)
	// The device went while we checked.
	if cur == nil {
		return http.StatusUnauthorized, unauthorized
	}
	// Start from the current entry, so that a new push token stays.
	nd := *cur
	nd.Keys, nd.keys = parsed.Keys, parsed.keys
	nd.addCall(from.nonce, from.time, s.Now())
	for _, d := range s.devices {
		if d == cur {
			continue
		}
		if why := nd.collides(d); why != "" {
			s.Log.Printf("keys refused: device=%q: %s", nd.Device, why)
			return http.StatusConflict, errorBody{Error: why}
		}
	}
	next := s.swappedLocked(cur, &nd)
	if err := s.saveLocked(next); err != nil {
		s.Log.Printf("keys: save: %v", err)
		return http.StatusInternalServerError, errorBody{Error: "cannot save the keys"}
	}
	s.publishLocked(next, cur, &nd)
	// The same device keeps its presence report, less the keys that are gone. A report from
	// before a key was added does not list that key, so it would hold the new key back from
	// sign-any. Then the report is dropped: the device sends a new one within 10 seconds.
	added := false
	for _, k := range nd.keys {
		if cur.findName(k.name) == nil {
			added = true
		}
	}
	if added {
		delete(s.presence, &nd)
	} else if p, ok := s.presence[&nd]; ok {
		var keys []string
		for _, k := range p.keys {
			if nd.findName(k) != nil {
				keys = append(keys, k)
			}
		}
		p.keys = keys
		s.presence[&nd] = p
	}
	s.failRemovedKeysLocked(&nd, "key removed")
	names := make([]string, len(nd.keys))
	for i, k := range nd.keys {
		names[i] = k.name
	}
	s.Log.Printf("keys device=%q keys=%s", nd.Device, strings.Join(names, ","))
	return http.StatusOK, map[string]any{"ok": true, "keys": names}
}

// Limits on the certificate the phone builds. The phone picks at most 8 hours
// and sets valid after a little before now. The extra minutes cover clock skew
// between the phone and the relay, and a slow touch of a YubiKey.
const (
	certMaxLife  = 8*60*60 + 5*60 // 8h05m, in seconds
	certPastSkew = 10 * 60        // valid after may be up to 10 minutes ago
	// A one-time certificate (key ID ends in " once") lets one login start
	// within 2 minutes. The extra minute covers clock skew.
	certOnceLife = 3 * 60
)

// errCertEarly is a certificate that is not valid yet. The SSH server would
// refuse it too.
var errCertEarly = errors.New("certificate is not valid yet")

// checkCert accepts a certificate blob only when it is the certificate the
// design says the phone builds for this request, signed by the paired key
// the request names, with a signature that verifies. Guard r with s.mu.
func (s *Server) checkCert(r *request, blob []byte) error {
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		return err
	}
	cert, ok := pub.(*ssh.Certificate)
	if !ok {
		return errors.New("not a certificate")
	}
	// It must be a user certificate.
	if cert.CertType != ssh.UserCert {
		return errors.New("not a user certificate")
	}
	// It must certify the key the client asked for.
	if !bytes.Equal(cert.Key.Marshal(), r.data) {
		return errors.New("certificate is for another key")
	}
	// It must be signed by the paired key the request names.
	if !bytes.Equal(cert.SignatureKey.Marshal(), r.pub.Marshal()) {
		return errors.New("certificate is signed by another key")
	}
	// It must name exactly one principal, the one for this relay.
	principal := "agent-sign-" + s.cfg.Name
	if len(cert.ValidPrincipals) != 1 || cert.ValidPrincipals[0] != principal {
		return errors.New("certificate must name only " + principal)
	}
	// It must carry no critical options. CheckCert lets source-address through.
	if len(cert.CriticalOptions) != 0 {
		return errors.New("certificate has critical options")
	}
	// Its only extension must be permit-pty with an empty value.
	if v, ok := cert.Extensions["permit-pty"]; len(cert.Extensions) != 1 || !ok || v != "" {
		return errors.New("certificate extensions must be permit-pty only")
	}
	if err := s.checkCertTimes(r, cert); err != nil {
		return err
	}
	checker := ssh.CertChecker{
		IsUserAuthority: func(auth ssh.PublicKey) bool {
			return bytes.Equal(auth.Marshal(), r.pub.Marshal())
		},
		Clock: s.Now,
	}
	// CheckCert verifies the signature and the validity window.
	return checker.CheckCert(principal, cert)
}

// checkCertTimes checks the validity window and the key ID against the clock
// and the request.
func (s *Server) checkCertTimes(r *request, cert *ssh.Certificate) error {
	now := s.Now().Unix()
	// Both times must fit in an int64, so the sums below cannot overflow.
	if cert.ValidAfter > math.MaxInt64/2 || cert.ValidBefore > math.MaxInt64/2 {
		return errors.New("certificate times out of range")
	}
	after, before := int64(cert.ValidAfter), int64(cert.ValidBefore)
	// It must not have ended already.
	if before <= now {
		return errors.New("certificate has expired")
	}
	// It must end at most 8h05m from now.
	if before-now > certMaxLife {
		return errors.New("certificate lasts too long")
	}
	if after > now {
		return errCertEarly
	}
	// It must not have started long ago.
	if after < now-certPastSkew {
		return errors.New("certificate start is not now")
	}
	// The whole window must be at most 8h05m plus the start skew.
	if before-after > certMaxLife+certPastSkew {
		return errors.New("certificate window is too long")
	}
	// The key ID must name this relay and this request, and its until= must
	// be the valid before time, written the plain way.
	m := certKeyID(s.cfg.Name, r.ID).FindStringSubmatch(cert.KeyId)
	if m == nil {
		return errors.New("certificate key ID does not match the request")
	}
	if m[1] != strconv.FormatInt(before, 10) {
		return errors.New("certificate key ID until= is not valid before")
	}
	// A one-time certificate is only a login window. The host's session cap
	// gives its session the normal cap, so it must end soon.
	if m[2] != "" && before-now > certOnceLife {
		return errors.New("one-time certificate lasts too long")
	}
	return nil
}

// certKeyID matches "agent-sign <relay name> req=<request id> until=<digits>",
// with " once" at the end for a one-time certificate.
func certKeyID(name, id string) *regexp.Regexp {
	return regexp.MustCompile(`^agent-sign ` + regexp.QuoteMeta(name) + ` req=` + regexp.QuoteMeta(id) + ` until=(\d+)( once)?$`)
}

// handleAnswer takes the phone's approval or denial. An approval passes on
// only when its signature verifies over data with the request's public key.
func (s *Server) handleAnswer(w http.ResponseWriter, path string, dev *Device, id string, body []byte) {
	var b struct {
		Approve   *bool  `json:"approve"`
		Signature string `json:"signature"`
	}
	if err := strictJSON(body, &b); err != nil || b.Approve == nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	var blob []byte
	if *b.Approve {
		var err error
		if blob, err = base64.StdEncoding.DecodeString(b.Signature); err != nil {
			blob = nil // refused below, after the checks of the request
		}
	}
	status, v := s.answer(dev, id, *b.Approve, blob)
	s.writeJSON(w, path, status, v)
}

// answer ends the request and returns the HTTP answer. The Request in it is a
// copy, so the caller can send it without the lock.
func (s *Server) answer(dev *Device, id string, approve bool, blob []byte) (int, any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	// The request may have ended while the machine slept, before its timer did.
	s.expireLocked(s.Now())
	r, ok := s.reqs[id]
	// Another device's request does not exist for this one.
	if !ok || !r.ownedBy(dev) {
		return http.StatusNotFound, errorBody{Error: "not found"}
	}
	if r.State != StatePending {
		return http.StatusConflict, r.Request
	}
	if !approve {
		s.finishLocked(r, StateDenied, "denied on "+dev.Device, nil)
		return http.StatusOK, r.Request
	}
	refuse := func(text string, err error) (int, any) {
		s.Log.Printf("answer refused: id=%s device=%q: %q", r.ID, dev.Device, clip(err.Error(), 200))
		return http.StatusBadRequest, errorBody{Error: text}
	}
	if r.cert {
		if err := s.checkCert(r, blob); err != nil {
			text := "bad certificate"
			switch {
			case dev.Relay != s.cfg.Name:
				text = fmt.Sprintf("bad certificate: the relay was renamed from %s to %s. Pair this device again", dev.Relay, s.cfg.Name)
			case errors.Is(err, errCertEarly):
				text = "bad certificate: the clock of this device is ahead of the relay's clock"
			}
			return refuse(text, err)
		}
		s.finishLocked(r, StateApproved, "", blob)
		return http.StatusOK, r.Request
	}
	sig, err := parseSignature(blob)
	if err != nil {
		return refuse("bad signature", err)
	}
	// The signature must be of the key's own type and verify over data.
	if sig.Format != r.pub.Type() {
		return refuse("bad signature", errors.New("signature of another key type"))
	}
	if err := r.pub.Verify(r.data, sig); err != nil {
		return refuse("bad signature", err)
	}
	s.finishLocked(r, StateApproved, "", blob)
	return http.StatusOK, r.Request
}
