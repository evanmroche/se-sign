package server

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"slices"
	"sort"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/caller"
)

// Request states.
const (
	StatePending  = "pending"
	StateApproved = "approved"
	StateDenied   = "denied"
	StateExpired  = "expired"
	StateFailed   = "failed"
)

// resultExpired is the result text of an expired request.
const resultExpired = "no answer in time"

// Bind is one session-bind@openssh.com that the client sent.
type Bind struct {
	HostKey    string `json:"host_key"`
	SessionID  string `json:"session_id"`
	Signature  string `json:"signature"`
	Forwarding bool   `json:"forwarding"`
}

// Request is the JSON object the phone reads.
type Request struct {
	ID        string      `json:"id"`
	Relay     string      `json:"relay"`
	RK        string      `json:"rk"`
	State     string      `json:"state"`
	Created   int64       `json:"created"`
	Expires   int64       `json:"expires"`
	Key       string      `json:"key"`
	Device    string      `json:"device"`
	PublicKey string      `json:"public_key"`
	Data      string      `json:"data"`
	Flags     uint32      `json:"flags"`
	Caller    caller.Info `json:"caller"`
	Binds     []Bind      `json:"binds"`
	Payload   *string     `json:"payload"`
	Result    *string     `json:"result"`
	// Remote is the URL of the repo's remote that the git wrapper sent with the payload,
	// without credentials. The phone shows it as the VM's claim.
	Remote *string `json:"remote,omitempty"`
	// Others names the other devices asked for the same signature at the same time (a
	// sign-any request). The first answer from any of them ends it on all of them.
	Others []string `json:"others,omitempty"`
	// Objects are the git objects that the git wrapper sent with the payload, in base64. The relay
	// does not read them. The phone uses them only after it has checked their hashes.
	Objects *string `json:"objects,omitempty"`
}

// request is a Request plus the relay's private state. Guard it with Server.mu.
type request struct {
	Request
	seq   uint64
	uid   uint32
	pub   ssh.PublicKey
	tk    []byte // the transport key of the device that holds the key
	data  []byte
	sig   []byte // the signature blob, or the certificate blob when cert is set
	cert  bool   // a cert@agent-sign.evanmroche.com request: data is the key to certify
	ended time.Time
	group *reqGroup // never nil
}

// reqGroup is the set of requests one client waits on: one per device asked. The first
// approval or denial ends the others. Guard it with Server.mu.
type reqGroup struct {
	members []*request
	winner  *request
	closed  bool
	done    chan struct{}
}

func newID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

// finishLocked ends a pending request and wakes the waiting client.
func (s *Server) finishLocked(r *request, state, result string, sig []byte) {
	if r.State != StatePending {
		return
	}
	r.State = state
	if result != "" {
		r.Result = &result
	}
	r.sig = sig
	r.ended = s.Now()
	s.groupUpdateLocked(r)
}

// groupUpdateLocked ends r's group when r was approved or denied, or when no member is
// still pending. The other members end as failed, with the reason.
func (s *Server) groupUpdateLocked(r *request) {
	g := r.group
	if g.closed {
		return
	}
	switch r.State {
	case StateApproved, StateDenied:
		g.closed = true
		if r.State == StateApproved {
			g.winner = r
		}
		for _, m := range g.members {
			if m != r {
				s.finishLocked(m, StateFailed, r.State+" on "+r.Device, nil)
			}
		}
		close(g.done)
		return
	}
	for _, m := range g.members {
		if m.State == StatePending {
			return
		}
	}
	g.closed = true
	close(g.done)
}

// expireLocked ends every pending request whose published expiry time has passed. It uses the
// wall clock: a timer stops while the machine sleeps, so after a wake it fires too late.
// Expires is rounded up, so a request never ends here before its timer.
func (s *Server) expireLocked(now time.Time) {
	for _, r := range s.reqs {
		if r.State == StatePending && now.Unix() >= r.Expires {
			s.finishLocked(r, StateExpired, resultExpired, nil)
		}
	}
}

// failAllLocked fails every pending request, for example on unpair.
func (s *Server) failAllLocked(result string) {
	for _, r := range s.reqs {
		s.finishLocked(r, StateFailed, result, nil)
	}
}

// failDeviceLocked fails the pending requests of one device.
func (s *Server) failDeviceLocked(d *Device, result string) {
	for _, r := range s.reqs {
		if r.ownedBy(d) {
			s.finishLocked(r, StateFailed, result, nil)
		}
	}
}

// failRemovedKeysLocked fails the pending requests of device d whose key d no
// longer holds under the same name with the same public key.
func (s *Server) failRemovedKeysLocked(d *Device, result string) {
	for _, r := range s.reqs {
		if r.State != StatePending || !r.ownedBy(d) {
			continue
		}
		if k := d.findName(r.Key); k == nil || !bytes.Equal(k.blob, r.pub.Marshal()) {
			s.finishLocked(r, StateFailed, result, nil)
		}
	}
}

// ownedBy reports whether the request belongs to device d.
func (r *request) ownedBy(d *Device) bool {
	return d != nil && bytes.Equal(r.tk, d.tkRaw)
}

// pendingLocked lists the pending requests of device d, oldest first.
func (s *Server) pendingLocked(d *Device) []Request {
	s.expireLocked(s.Now())
	var rs []*request
	for _, r := range s.reqs {
		if r.State == StatePending && r.ownedBy(d) {
			rs = append(rs, r)
		}
	}
	sort.Slice(rs, func(i, j int) bool { return rs[i].seq < rs[j].seq })
	out := make([]Request, 0, len(rs))
	for _, r := range rs {
		out = append(out, r.Request)
	}
	return out
}

// pendingForUIDLocked counts the pending client requests of uid. The requests of one group
// count once.
func (s *Server) pendingForUIDLocked(uid uint32) int {
	s.expireLocked(s.Now())
	groups := map[*reqGroup]bool{}
	for _, r := range s.reqs {
		if r.State == StatePending && r.uid == uid {
			groups[r.group] = true
		}
	}
	return len(groups)
}

// rateEntry is one request the rate limit counted.
type rateEntry struct {
	t   time.Time
	uid uint32
}

// inRateWindow reports whether t is less than one rate window away from now. It uses the wall
// clock, because the monotonic clock stops while the machine sleeps. Counting the distance both
// ways ends an entry that a clock set back left far in the future.
func (s *Server) inRateWindow(t, now time.Time) bool {
	return now.Round(0).Sub(t.Round(0)).Abs() < s.rateWindow
}

func (s *Server) pruneRate(now time.Time) {
	s.rateLog = slices.DeleteFunc(s.rateLog, func(e rateEntry) bool { return !s.inRateWindow(e.t, now) })
}

// rateMaxUID is the per-uid cap: half of rate.max, at least 1.
func (s *Server) rateMaxUID() int {
	return max(s.rateMax/2, 1)
}

// rateAllowLocked enforces the request caps per window. It records the
// request only when it allows it, so refused requests do not count. The
// first refusal by the total cap in a window sends one ntfy, and so does the
// first refusal of each uid by its own cap. It returns the reason for a
// refusal, or "" when it allows the request.
func (s *Server) rateAllowLocked(now time.Time, uid uint32) string {
	s.pruneRate(now)
	n := 0
	for _, e := range s.rateLog {
		if e.uid == uid {
			n++
		}
	}
	// One uid gets at most half of the slots, so it cannot lock out the others.
	if n >= s.rateMaxUID() {
		s.noticeUIDLocked(now, uid)
		return "rate limit for uid"
	}
	// At most rate.max requests per window in total.
	if len(s.rateLog) >= s.rateMax {
		if s.Notify != nil && !s.inRateWindow(s.lastNotice, now) {
			s.lastNotice = now
			go s.Notify("Agent Sign on " + s.cfg.Name + ": more than the allowed requests in the window. The relay refuses new requests.")
		}
		return "rate limit"
	}
	s.rateLog = append(s.rateLog, rateEntry{t: now, uid: uid})
	return ""
}

// noticeUIDLocked sends one ntfy per window when uid is over its own cap. With one agent user
// the total cap is never reached, so this is the only alert about a runaway agent there. It
// does not use lastNotice, so one noisy uid cannot hide the notice about the total cap.
func (s *Server) noticeUIDLocked(now time.Time, uid uint32) {
	if s.Notify == nil {
		return
	}
	for u, t := range s.agent.uidNotice {
		if !s.inRateWindow(t, now) {
			delete(s.agent.uidNotice, u)
		}
	}
	if _, sent := s.agent.uidNotice[uid]; sent {
		return
	}
	if s.agent.uidNotice == nil {
		s.agent.uidNotice = map[uint32]time.Time{}
	}
	s.agent.uidNotice[uid] = now
	go s.Notify(fmt.Sprintf("Agent Sign on %s: uid %d made more than its allowed requests in the window. The relay refuses its new requests.", s.cfg.Name, uid))
}
