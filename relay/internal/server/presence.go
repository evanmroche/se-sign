package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"time"
)

// Presence limits from the design.
const (
	presenceFresh   = 20 * time.Second // an older report counts as inactive
	maxPresenceKeys = 16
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
		s.writeJSON(w, path, http.StatusUnauthorized, unauthorized)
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
