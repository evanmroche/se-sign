// Package server is the Agent Sign relay: the ssh-agent socket, the phone's HTTP
// API, and the control socket. It never signs anything itself. It only passes
// the phone's signature on.
package server

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha512"
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
)

// Fixed lifetimes from the design.
const (
	pairCodeLifetime = 10 * time.Minute
	finishedKeep     = 10 * time.Minute
	nonceKeep        = 10 * time.Minute
	payloadKeep      = 120 * time.Second
	clockSkew        = 120 // seconds
	maxPendingPerUID = 3
	maxPayloadsUID   = 16
	maxObjectsUID    = 4                // payloads of one uid that keep their git objects
	maxAgentConns    = 32               // agent connections open at once, in total
	maxAgentConnsUID = 8                // agent connections open at once, per uid
	agentIdle        = 10 * time.Minute // an agent connection may wait this long for a message
)

// Pusher sends one push to a paired device.
type Pusher interface {
	Send(ctx context.Context, env, deviceToken string, n apns.Notification) error
	// Clear asks the device to remove the banner of request n (a background push).
	Clear(ctx context.Context, env, deviceToken string, n apns.Notification) error
	// HasKey is false when the key for env did not load.
	HasKey(env string) bool
}

// Server holds all relay state. Create it with New.
type Server struct {
	cfg        Config
	stateDir   string
	key        ed25519.PrivateKey
	pub        ed25519.PublicKey
	rk         string
	allow      []net.IP
	Timeout    time.Duration
	rateMax    int
	rateWindow time.Duration

	// Agent connection limits. Tests lower them.
	agentMax    int
	agentMaxUID int
	agentIdle   time.Duration
	// escalateAfter is how long a sign-any request waits on the device the owner is at
	// before the other devices get their push.
	escalateAfter time.Duration
	sweepEvery    time.Duration

	agent agentState // the agent socket's own state, see agent.go

	// Log gets one line per request. Never data or payload.
	Log *log.Logger
	// Push is nil when APNs is not set up. Requests then wait in the app's list.
	Push Pusher
	// PushProblem says why push is off although the config asks for it. Set it before serving.
	PushProblem string
	// Version and Commit name this build. Set them before serving.
	Version, Commit string
	// UpdateState is the file in which the updater, as root, reports what it does. Empty: this
	// relay has no updater of its own, because the desk on the same Mac installs it.
	UpdateState string
	// UpdateRequest is the file that the relay writes to start the updater.
	UpdateRequest string
	// Notify sends one ntfy message. Nil means ntfy is off.
	Notify func(msg string)
	// Now is the clock. Tests replace it.
	Now func() time.Time

	mu         sync.Mutex
	devices    []*Device // never changed in place: a change makes a new slice
	code       []byte
	codeExp    time.Time
	reqs       map[string]*request
	seq        uint64
	payloads   map[uint32]map[[sha512.Size]byte]payloadEntry
	rateLog    []rateEntry
	lastNotice time.Time
	nonces     map[[16]byte]time.Time
	conns      int                   // open agent connections
	connsUID   map[uint32]int        // open agent connections per uid
	presence   map[*Device]presence  // last presence report per paired device
	pushes     map[string]*pushState // last push result per device name
	unsaved    bool                  // pairing.json does not hold the current devices
	blocked    map[string]bool       // removed devices whose unpair reported a failed save, until the owner repeats it

	started    time.Time
	lastUpdate time.Time // when the relay last started the updater

	refusals refusalLimiter
}

type payloadEntry struct {
	data    []byte
	remote  string // the repo's remote, as the caller claims it, or ""
	objects []byte // the git objects that came with it, unread, or nil
	expires time.Time
}

// New loads the relay key (making it on first start) and the pairing.
func New(cfg Config, stateDir string, logger *log.Logger) (*Server, error) {
	if err := cfg.Check(); err != nil {
		return nil, err
	}
	keyPath, pairPath := filepath.Join(stateDir, "relay.key"), filepath.Join(stateDir, "pairing.json")
	ds, err := loadDevices(pairPath)
	if err != nil {
		return nil, err
	}
	_, statErr := os.Stat(keyPath)
	newKey := errors.Is(statErr, fs.ErrNotExist)
	if newKey && len(ds) > 0 {
		// Each device pins the old key, so a new one would only look healthy.
		return nil, fmt.Errorf("%s is missing, but %s has paired devices. Restore relay.key from a backup. Without a backup, delete pairing.json and pair each device again", keyPath, pairPath)
	}
	key, err := LoadOrCreateKey(keyPath)
	if err != nil {
		return nil, err
	}
	s := &Server{
		cfg:           cfg,
		stateDir:      stateDir,
		key:           key,
		pub:           key.Public().(ed25519.PublicKey),
		Timeout:       time.Duration(cfg.TimeoutSeconds) * time.Second,
		rateMax:       cfg.Rate.Max,
		rateWindow:    time.Duration(cfg.Rate.WindowSeconds) * time.Second,
		agentMax:      maxAgentConns,
		agentMaxUID:   maxAgentConnsUID,
		agentIdle:     agentIdle,
		escalateAfter: 15 * time.Second,
		sweepEvery:    time.Minute,
		Log:           logger,
		Now:           time.Now,
		Version:       "dev",
		Commit:        "dev",
		started:       time.Now(),
		devices:       ds,
		reqs:          map[string]*request{},
		payloads:      map[uint32]map[[sha512.Size]byte]payloadEntry{},
		nonces:        map[[16]byte]time.Time{},
		connsUID:      map[uint32]int{},
		presence:      map[*Device]presence{},
		pushes:        map[string]*pushState{},
		blocked:       map[string]bool{},
	}
	s.rk = RK(s.pub)
	if newKey {
		logger.Printf("made a new relay key, rk=%s", s.rk)
	}
	noName := false
	for _, d := range ds {
		if d.Relay == "" {
			d.Relay = cfg.Name
			noName = true
		}
		if d.PushOff != nil && d.APNsToken == "" {
			s.pushes[d.Device] = &pushState{at: time.Unix(d.PushOff.At, 0), reason: d.PushOff.Reason}
		}
		for _, c := range d.Calls {
			if n, err := base64.RawURLEncoding.DecodeString(c.Nonce); err == nil && len(n) == 16 {
				s.nonces[[16]byte(n)] = time.Unix(c.Time, 0).Add(nonceKeep)
			}
		}
	}
	if noName {
		// Save the name now. After a rename the next start could not know the old one.
		s.applyLocked(ds)
	}
	for _, p := range append(cfg.Warnings(), s.renamedLocked()...) {
		logger.Printf("warning: %s", p)
	}
	for _, a := range cfg.AllowFrom {
		s.allow = append(s.allow, net.ParseIP(a))
	}
	if cfg.NtfyURL != "" {
		s.Notify = func(msg string) { postNtfy(cfg.NtfyURL, msg, logger) }
	}
	return s, nil
}

func (s *Server) pairingPath() string { return filepath.Join(s.stateDir, "pairing.json") }

// hasDeviceLocked reports whether d is still one of the paired devices.
func (s *Server) hasDeviceLocked(d *Device) bool {
	for _, x := range s.devices {
		if x == d {
			return true
		}
	}
	return false
}

// currentDeviceLocked returns the paired entry with this transport key, or nil.
// A save of a token or of keys makes a new entry, so a call must not rely on
// the entry it found earlier.
func (s *Server) currentDeviceLocked(tk []byte) *Device {
	for _, d := range s.devices {
		if bytes.Equal(d.tkRaw, tk) {
			return d
		}
	}
	return nil
}

// swappedLocked returns the device list with nd in the place of old.
func (s *Server) swappedLocked(old, nd *Device) []*Device {
	next := make([]*Device, len(s.devices))
	for i, d := range s.devices {
		next[i] = d
		if d == old {
			next[i] = nd
		}
	}
	return next
}

// publishLocked makes next, with nd in the place of old, the current list. The
// same device keeps its presence report.
func (s *Server) publishLocked(next []*Device, old, nd *Device) {
	s.devices = next
	if p, ok := s.presence[old]; ok {
		s.presence[nd] = p
		delete(s.presence, old)
	}
}

// saveLocked writes next to pairing.json.
func (s *Server) saveLocked(next []*Device) error {
	err := saveDevices(s.pairingPath(), next)
	if errors.Is(err, errNotSynced) {
		s.Log.Printf("pairing.json: saved, but a power loss may undo it: %v", err)
		err = nil
	}
	if err == nil {
		s.unsaved = false
	}
	return err
}

// applyLocked is for a change that counts even when the disk refuses it, such as
// a removed device: the caller has changed or will change memory in any case.
// The sweeper tries a failed save again.
func (s *Server) applyLocked(next []*Device) error {
	err := s.saveLocked(next)
	if err != nil {
		s.unsaved = true
		s.Log.Printf("pairing.json: cannot save, will try again: %v", err)
	}
	return err
}

// retrySave writes the current devices when an earlier save failed.
func (s *Server) retrySave() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.unsaved && s.saveLocked(s.devices) == nil {
		s.Log.Printf("pairing.json: saved now")
	}
}

// renamedLocked says which devices paired under another relay name.
func (s *Server) renamedLocked() []string {
	var out []string
	for _, d := range s.devices {
		if d.Relay != s.cfg.Name {
			out = append(out, fmt.Sprintf("the relay was %q when device %q paired and is now %q. Certificates from that device fail until it pairs again", d.Relay, d.Device, s.cfg.Name))
		}
	}
	return out
}

// PublicKey returns the relay's Ed25519 public key.
func (s *Server) PublicKey() ed25519.PublicKey { return s.pub }

// RK returns the relay ID.
func (s *Server) RK() string { return s.rk }

// Sweep drops finished requests, nonces, and payloads past their keep time.
func (s *Server) Sweep() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sweepLocked(s.Now())
}

func (s *Server) sweepLocked(now time.Time) {
	s.expireLocked(now)
	for id, r := range s.reqs {
		if r.State != StatePending && now.Sub(r.ended) > finishedKeep {
			delete(s.reqs, id)
		}
	}
	for n, exp := range s.nonces {
		if now.After(exp) {
			delete(s.nonces, n)
		}
	}
	for uid, m := range s.payloads {
		for h, e := range m {
			if now.After(e.expires) {
				delete(m, h)
			}
		}
		if len(m) == 0 {
			delete(s.payloads, uid)
		}
	}
	s.pruneRate(now)
	s.prunePresenceLocked()
}

// RunSweeper calls Sweep every sweepEvery (a minute) until ctx ends. It also repeats a failed save.
func (s *Server) RunSweeper(ctx context.Context) {
	t := time.NewTicker(s.sweepEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.Sweep()
			s.retrySave()
		}
	}
}

func postNtfy(url, msg string, logger *log.Logger) {
	c := &http.Client{Timeout: 10 * time.Second}
	resp, err := c.Post(url, "text/plain", strings.NewReader(msg))
	if err != nil {
		logger.Printf("ntfy: %v", err)
		return
	}
	resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		logger.Printf("ntfy: status %d", resp.StatusCode)
	}
}
