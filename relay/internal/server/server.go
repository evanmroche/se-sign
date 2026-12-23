// Package server is the SE Sign relay: the ssh-agent socket, the phone's HTTP
// API, and the control socket. It never signs anything itself. It only passes
// the phone's signature on.
package server

import (
	"context"
	"crypto/ed25519"
	"crypto/sha512"
	"log"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/evanmroche/se-sign/relay/internal/apns"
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
	maxAgentConns    = 32               // agent connections open at once, in total
	maxAgentConnsUID = 8                // agent connections open at once, per uid
	agentIdle        = 10 * time.Minute // an agent connection may wait this long for a message
)

// Pusher sends one push to a paired device.
type Pusher interface {
	Send(ctx context.Context, env, deviceToken string, n apns.Notification) error
	// Clear asks the device to remove the banner of request n (a background push).
	Clear(ctx context.Context, env, deviceToken string, n apns.Notification) error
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

	agent agentState // the agent socket's own state, see agent.go

	// Log gets one line per request. Never data or payload.
	Log *log.Logger
	// Push is nil when APNs is not set up. Requests then wait in the app's list.
	Push Pusher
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
	conns      int                  // open agent connections
	connsUID   map[uint32]int       // open agent connections per uid
	presence   map[*Device]presence // last presence report per paired device
}

type payloadEntry struct {
	data    []byte
	remote  string // the repo's remote, as the caller claims it, or ""
	expires time.Time
}

// New loads the relay key (making it on first start) and the pairing.
func New(cfg Config, stateDir string, logger *log.Logger) (*Server, error) {
	if err := cfg.Check(); err != nil {
		return nil, err
	}
	key, err := LoadOrCreateKey(filepath.Join(stateDir, "relay.key"))
	if err != nil {
		return nil, err
	}
	ds, err := loadDevices(filepath.Join(stateDir, "pairing.json"))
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
		Log:           logger,
		Now:           time.Now,
		devices:       ds,
		reqs:          map[string]*request{},
		payloads:      map[uint32]map[[sha512.Size]byte]payloadEntry{},
		nonces:        map[[16]byte]time.Time{},
		connsUID:      map[uint32]int{},
		presence:      map[*Device]presence{},
	}
	s.rk = RK(s.pub)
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

// RunSweeper calls Sweep every minute until ctx ends.
func (s *Server) RunSweeper(ctx context.Context) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			s.Sweep()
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
