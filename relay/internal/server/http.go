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
	"io"
	"math"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"
)

// maxBody caps every request body from the phone.
const maxBody = 64 << 10

type errorBody struct {
	Error string `json:"error"`
}

// Handler returns the phone's HTTP API. Every response is JSON and signed.
func (s *Server) Handler() http.Handler { return http.HandlerFunc(s.serveHTTP) }

// writeJSON signs and sends a response. The signature covers
// "se-sign-relay-v1\n" + path + "\n" + body.
func (s *Server) writeJSON(w http.ResponseWriter, path string, status int, v any) {
	body, err := json.Marshal(v)
	if err != nil {
		status = http.StatusInternalServerError
		body = []byte(`{"error":"internal error"}`)
	}
	msg := make([]byte, 0, len(body)+len(path)+20)
	msg = append(msg, "se-sign-relay-v1\n"...)
	msg = append(msg, path...)
	msg = append(msg, '\n')
	msg = append(msg, body...)
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Cache-Control", "no-store")
	h.Set("SE-Sign-Signature", base64.StdEncoding.EncodeToString(ed25519.Sign(s.key, msg)))
	w.WriteHeader(status)
	w.Write(body)
}

func (s *Server) fail(w http.ResponseWriter, path string, status int, text string) {
	s.writeJSON(w, path, status, errorBody{Error: text})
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
	if !s.allowed(r.RemoteAddr) {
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
	// dev is the device whose transport key signed the call.
	var dev *Device
	auth := func() bool {
		if dev = s.authPhone(r, body); dev == nil {
			s.fail(w, path, http.StatusUnauthorized, "unauthorized")
			return false
		}
		return true
	}

	switch {
	case path == "/v1/pair":
		if method(http.MethodPost) {
			s.handlePair(w, path, body)
		}
	case path == "/v1/token":
		if method(http.MethodPost) && auth() {
			s.handleToken(w, path, dev, body)
		}
	case path == "/v1/keys":
		if method(http.MethodPost) && auth() {
			s.handleKeys(w, path, dev, body)
		}
	case path == "/v1/presence":
		if method(http.MethodPost) && auth() {
			s.handlePresence(w, path, dev, body)
		}
	case path == "/v1/requests":
		if method(http.MethodGet) && auth() {
			s.mu.Lock()
			list := s.pendingLocked(dev)
			s.mu.Unlock()
			s.writeJSON(w, path, http.StatusOK, map[string][]Request{"requests": list})
		}
	case strings.HasPrefix(path, "/v1/requests/"):
		rest := strings.TrimPrefix(path, "/v1/requests/")
		if id, ok := strings.CutSuffix(rest, "/answer"); ok && validID(id) {
			if method(http.MethodPost) && auth() {
				s.handleAnswer(w, path, dev, id, body)
			}
			return
		}
		if !validID(rest) {
			s.fail(w, path, http.StatusNotFound, "not found")
			return
		}
		if method(http.MethodGet) && auth() {
			s.mu.Lock()
			req, ok := s.reqs[rest]
			// Another device's request does not exist for this one.
			ok = ok && req.ownedBy(dev)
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
	default:
		s.fail(w, path, http.StatusNotFound, "not found")
	}
}

// validID accepts only the b64url form of 16 bytes.
func validID(id string) bool {
	b, err := base64.RawURLEncoding.Strict().DecodeString(id)
	return err == nil && len(b) == 16
}

// authPhone checks the phone's three headers and returns the device whose
// transport key made the signature, or nil. It enforces the signature, the
// 120-second clock window, and single use of each nonce.
func (s *Server) authPhone(r *http.Request, body []byte) *Device {
	ts := r.Header.Get("SE-Sign-Time")
	nonce := r.Header.Get("SE-Sign-Nonce")
	authB64 := r.Header.Get("SE-Sign-Auth")
	if ts == "" || nonce == "" || authB64 == "" || !allDigits(ts) {
		return nil
	}
	t, err := strconv.ParseInt(ts, 10, 64)
	if err != nil {
		return nil
	}
	now := s.Now()
	if d := now.Unix() - t; d > clockSkew || d < -clockSkew {
		return nil
	}
	nb, err := base64.RawURLEncoding.Strict().DecodeString(nonce)
	if err != nil || len(nb) != 16 {
		return nil
	}
	der, err := base64.StdEncoding.DecodeString(authB64)
	if err != nil {
		return nil
	}
	s.mu.Lock()
	ds := s.devices
	s.mu.Unlock()
	bodySum := sha256.Sum256(body)
	msg := "se-sign-phone-v1\n" + r.Method + "\n" + r.URL.Path + "\n" + ts + "\n" + nonce + "\n" + hex.EncodeToString(bodySum[:])
	sum := sha256.Sum256([]byte(msg))
	// The headers name no device. Try each one (at most 4).
	var dev *Device
	for _, d := range ds {
		if ecdsa.VerifyASN1(d.transport, sum[:], der) {
			dev = d
			break
		}
	}
	if dev == nil {
		return nil
	}
	var key [16]byte
	copy(key[:], nb)
	s.mu.Lock()
	defer s.mu.Unlock()
	// The device must not have changed or gone while we checked.
	if !s.hasDeviceLocked(dev) {
		return nil
	}
	// A nonce works once in its keep time.
	if _, seen := s.nonces[key]; seen {
		return nil
	}
	s.nonces[key] = now.Add(nonceKeep)
	return dev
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
// The new device replaces every device with the same name, the same
// transport key, or a key blob in common. A key name or blob held by a device
// it does not replace, or a fifth device, is refused with 409.
func (s *Server) handlePair(w http.ResponseWriter, path string, body []byte) {
	var b pairBody
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	code, err := base64.RawURLEncoding.Strict().DecodeString(b.Code)
	if err != nil || len(code) != 16 {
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
	}
	if err := nd.check(); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	s.mu.Lock()
	// The code must match, be under 10 minutes old, and not used yet.
	if s.code == nil || !now.Before(s.codeExp) || subtle.ConstantTimeCompare(s.code, code) != 1 {
		s.mu.Unlock()
		s.fail(w, path, http.StatusUnauthorized, "bad pairing code")
		return
	}
	var keep, gone []*Device
	for _, d := range s.devices {
		if nd.replaces(d) {
			gone = append(gone, d)
			continue
		}
		// A refusal leaves the code usable, so the user can unpair and retry.
		if why := nd.collides(d); why != "" {
			s.mu.Unlock()
			s.fail(w, path, http.StatusConflict, why)
			return
		}
		keep = append(keep, d)
	}
	if len(keep) >= maxDevices {
		s.mu.Unlock()
		s.fail(w, path, http.StatusConflict, "the relay holds 4 devices already")
		return
	}
	next := append(keep, nd)
	if err := saveDevices(s.pairingPath(), next); err != nil {
		s.mu.Unlock()
		s.Log.Printf("pair: save: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "cannot save the pairing")
		return
	}
	s.code = nil
	s.devices = next
	for _, d := range gone {
		s.failDeviceLocked(d, "pairing changed")
	}
	s.prunePresenceLocked()
	s.mu.Unlock()
	s.Log.Printf("paired device=%q env=%s replaced=%d devices=%d", nd.Device, nd.APNsEnv, len(gone), len(next))
	s.writeJSON(w, path, http.StatusOK, map[string]string{"relay": s.cfg.Name, "rk": s.rk})
}

// handleToken updates the push token of the device that signed the call.
func (s *Server) handleToken(w http.ResponseWriter, path string, dev *Device, body []byte) {
	var b struct {
		APNsToken string `json:"apns_token"`
		APNsEnv   string `json:"apns_env"`
	}
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	if err := checkAPNs(b.APNsToken, b.APNsEnv); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]*Device, len(s.devices))
	found := false
	for i, d := range s.devices {
		next[i] = d
		if d == dev {
			nd := *d
			nd.APNsToken, nd.APNsEnv = b.APNsToken, b.APNsEnv
			next[i] = &nd
			// The same device keeps its presence report.
			if p, ok := s.presence[d]; ok {
				s.presence[&nd] = p
				delete(s.presence, d)
			}
			found = true
		}
	}
	if !found {
		s.fail(w, path, http.StatusUnauthorized, "unauthorized")
		return
	}
	if err := saveDevices(s.pairingPath(), next); err != nil {
		s.Log.Printf("token: save: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "cannot save the token")
		return
	}
	s.devices = next
	s.writeJSON(w, path, http.StatusOK, map[string]bool{"ok": true})
}

// handleKeys replaces the whole key set of the device that signed the call.
// The new set follows the pairing rules, and no key name or blob may be held
// by another device. Pending requests of the device whose key is gone or
// changed fail with "key removed".
func (s *Server) handleKeys(w http.ResponseWriter, path string, dev *Device, body []byte) {
	var b struct {
		Keys map[string]string `json:"keys"`
	}
	if err := strictJSON(body, &b); err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	// A published Device never changes, so work on a copy.
	nd := *dev
	nd.Keys = b.Keys
	if err := nd.check(); err != nil {
		s.fail(w, path, http.StatusBadRequest, err.Error())
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]*Device, len(s.devices))
	found := false
	for i, d := range s.devices {
		next[i] = d
		if d == dev {
			next[i] = &nd
			found = true
			continue
		}
		if why := nd.collides(d); why != "" {
			s.fail(w, path, http.StatusConflict, why)
			return
		}
	}
	// The device changed or went while we checked.
	if !found {
		s.fail(w, path, http.StatusUnauthorized, "unauthorized")
		return
	}
	if err := saveDevices(s.pairingPath(), next); err != nil {
		s.Log.Printf("keys: save: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "cannot save the keys")
		return
	}
	s.devices = next
	// The same device keeps its presence report, less the keys that are gone. A report from
	// before a key was added does not list that key, so it would hold the new key back from
	// sign-any. Then the report is dropped: the device sends a new one within 10 seconds.
	added := false
	for _, k := range nd.keys {
		if dev.findName(k.name) == nil {
			added = true
		}
	}
	if added {
		delete(s.presence, dev)
	} else if p, ok := s.presence[dev]; ok {
		var keys []string
		for _, k := range p.keys {
			if nd.findName(k) != nil {
				keys = append(keys, k)
			}
		}
		p.keys = keys
		s.presence[&nd] = p
		delete(s.presence, dev)
	}
	s.failRemovedKeysLocked(&nd, "key removed")
	names := make([]string, len(nd.keys))
	for i, k := range nd.keys {
		names[i] = k.name
	}
	s.Log.Printf("keys device=%q keys=%s", nd.Device, strings.Join(names, ","))
	s.writeJSON(w, path, http.StatusOK, map[string]any{"ok": true, "keys": names})
}

// Limits on the certificate the phone builds. The phone picks at most 8 hours
// and sets valid after to now minus 60 seconds. The extra 5 minutes cover
// clock skew between the phone and the relay.
const (
	certMaxLife  = 8*60*60 + 5*60 // 8h05m, in seconds
	certPastSkew = 5 * 60         // valid after may be up to 5 minutes ago
	certNextSkew = 60             // valid after may be up to 1 minute ahead
	// A one-time certificate (key ID ends in " once") lets one login start
	// within 2 minutes. The extra minute covers clock skew.
	certOnceLife = 3 * 60
)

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
	principal := "se-sign-" + s.cfg.Name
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
	// It must start close to now, not long ago and not later.
	if after < now-certPastSkew || after > now+certNextSkew {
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

// certKeyID matches "se-sign <relay name> req=<request id> until=<digits>",
// with " once" at the end for a one-time certificate.
func certKeyID(name, id string) *regexp.Regexp {
	return regexp.MustCompile(`^se-sign ` + regexp.QuoteMeta(name) + ` req=` + regexp.QuoteMeta(id) + ` until=(\d+)( once)?$`)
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
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.reqs[id]
	// Another device's request does not exist for this one.
	if !ok || !r.ownedBy(dev) {
		s.fail(w, path, http.StatusNotFound, "not found")
		return
	}
	if r.State != StatePending {
		s.writeJSON(w, path, http.StatusConflict, r.Request)
		return
	}
	if !*b.Approve {
		s.finishLocked(r, StateDenied, "denied on "+dev.Device, nil)
		s.writeJSON(w, path, http.StatusOK, r.Request)
		return
	}
	blob, err := base64.StdEncoding.DecodeString(b.Signature)
	if err != nil {
		s.fail(w, path, http.StatusBadRequest, "bad signature")
		return
	}
	if r.cert {
		if err := s.checkCert(r, blob); err != nil {
			s.fail(w, path, http.StatusBadRequest, "bad certificate")
			return
		}
		s.finishLocked(r, StateApproved, "", blob)
		s.writeJSON(w, path, http.StatusOK, r.Request)
		return
	}
	sig, err := parseSignature(blob)
	// The signature must be of the key's own type and verify over data.
	if err != nil || sig.Format != r.pub.Type() || r.pub.Verify(r.data, sig) != nil {
		s.fail(w, path, http.StatusBadRequest, "bad signature")
		return
	}
	s.finishLocked(r, StateApproved, "", blob)
	s.writeJSON(w, path, http.StatusOK, r.Request)
}
