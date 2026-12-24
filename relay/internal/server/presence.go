package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// Presence and pick limits from the design.
const (
	presenceFresh    = 20 * time.Second // an older report counts as inactive
	maxPresenceKeys  = 16
	maxPickNames     = 8
	extPick          = "pick@agent-sign.evanmroche.com"
	maxPickContents  = maxPickNames * 33
	pickReasonActive = "active"
	pickReasonFall   = "fallback"
)

// presence is the last report of one device, with the relay's receive time.
type presence struct {
	active bool
	keys   []string
	at     time.Time
}

// handlePresence stores the report of the device that signed the call.
func (s *Server) handlePresence(w http.ResponseWriter, path string, dev *Device, body []byte) {
	var b struct {
		Active *bool     `json:"active"`
		Keys   *[]string `json:"keys"`
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&b); err != nil || dec.More() || b.Active == nil || b.Keys == nil {
		s.fail(w, path, http.StatusBadRequest, "bad JSON")
		return
	}
	keys := *b.Keys
	if len(keys) > maxPresenceKeys {
		s.fail(w, path, http.StatusBadRequest, "too many keys")
		return
	}
	seen := map[string]bool{}
	for _, k := range keys {
		if seen[k] {
			s.fail(w, path, http.StatusBadRequest, "duplicate key name")
			return
		}
		seen[k] = true
	}
	// The device must still be paired. Look it up by its transport key: a token or keys call that
	// ends at this moment stores a new value for the same device.
	s.mu.Lock()
	dev = s.currentDeviceLocked(dev.tkRaw)
	paired := dev != nil
	if paired {
		// Ignore a name that is not one of this device's own keys. The device can have a key
		// that this relay does not know yet, and the rest of the report still counts.
		known := make([]string, 0, len(keys))
		for _, k := range keys {
			if dev.findName(k) != nil {
				known = append(known, k)
			}
		}
		// Wall clock: a report also ages while the machine sleeps.
		s.presence[dev] = presence{active: *b.Active, keys: known, at: s.Now().Round(0)}
	}
	s.mu.Unlock()
	// Write the answer without the lock, so a slow reader cannot hold up the relay.
	if !paired {
		s.fail(w, path, http.StatusUnauthorized, "unauthorized")
		return
	}
	s.writeJSON(w, path, http.StatusOK, map[string]bool{"ok": true})
}

// activeLocked reports whether d has a fresh active report that lists key.
func (s *Server) activeLocked(d *Device, key string, now time.Time) bool {
	p, ok := s.presence[d]
	if !ok || !p.active || now.Sub(p.at) > presenceFresh || now.Before(p.at) {
		return false
	}
	for _, k := range p.keys {
		if k == key {
			return true
		}
	}
	return false
}

// mayAskLocked reports whether a sign-any request may go to key on d: always, unless d has a
// fresh presence report that does not list key (a YubiKey that is out, a locked Mac).
func (s *Server) mayAskLocked(d *Device, key string, now time.Time) bool {
	p, ok := s.presence[d]
	if !ok || now.Sub(p.at) > presenceFresh || now.Before(p.at) {
		return true
	}
	for _, k := range p.keys {
		if k == key {
			return true
		}
	}
	return false
}

// prunePresenceLocked drops reports of devices that are no longer paired.
func (s *Server) prunePresenceLocked() {
	for d := range s.presence {
		if !s.hasDeviceLocked(d) {
			delete(s.presence, d)
		}
	}
}

// parsePickNames reads the candidate list "a,b,c".
func parsePickNames(contents []byte) ([]string, error) {
	r := sshwire.NewReader(contents)
	list := r.String()
	if r.Done() != nil || len(list) == 0 || len(list) > maxPickContents {
		return nil, errors.New("bad pick contents")
	}
	names := strings.Split(string(list), ",")
	if len(names) > maxPickNames {
		return nil, errors.New("too many candidates")
	}
	for _, n := range names {
		if !keyNameRE.MatchString(n) {
			return nil, errors.New("bad candidate name")
		}
	}
	return names, nil
}

// pick handles pick@agent-sign.evanmroche.com. It answers SUCCESS, string key name,
// string public key blob for the first candidate whose device is active and
// lists that key, else for the last candidate that is a paired key. No valid
// candidate: FAILURE. It makes no request and needs no phone.
func (s *Server) pick(st *agentConn, contents []byte) []byte {
	c := st.caller
	names, err := parsePickNames(contents)
	if err != nil {
		s.logLimited(c.UID, "pick user=%s uid=%d pid=%d exe=%q candidates=- chosen=- reason=%q", c.User, c.UID, c.PID, c.Exe, err.Error())
		return failure
	}
	now := s.Now()
	s.mu.Lock()
	var chosen *pairedKey
	reason := "no paired candidate"
	for _, n := range names {
		for _, d := range s.devices {
			if k := d.findName(n); k != nil && s.activeLocked(d, n, now) {
				chosen, reason = k, pickReasonActive
				break
			}
		}
		if chosen != nil {
			break
		}
	}
	if chosen == nil {
		for i := len(names) - 1; i >= 0 && chosen == nil; i-- {
			for _, d := range s.devices {
				if k := d.findName(names[i]); k != nil {
					chosen, reason = k, pickReasonFall
					break
				}
			}
		}
	}
	var name string
	var blob []byte
	if chosen != nil {
		name, blob = chosen.name, chosen.blob
	}
	s.mu.Unlock()

	cands := strings.Join(names, ",")
	if chosen == nil {
		s.logLimited(c.UID, "pick user=%s uid=%d pid=%d exe=%q candidates=%s chosen=- reason=%q", c.User, c.UID, c.PID, c.Exe, cands, reason)
		return failure
	}
	s.logLimited(c.UID, "pick user=%s uid=%d pid=%d exe=%q candidates=%s chosen=%s reason=%s", c.User, c.UID, c.PID, c.Exe, cands, name, reason)
	out := sshwire.AppendString([]byte{agentSuccess}, []byte(name))
	return sshwire.AppendString(out, blob)
}
