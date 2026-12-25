package server

import (
	"bytes"
	"context"
	"crypto/sha512"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/caller"
	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

// ssh-agent message numbers (draft-miller-ssh-agent).
const (
	agentFailure          = 5
	agentSuccess          = 6
	agentRequestIDs       = 11
	agentIdentitiesAnswer = 12
	agentSignRequest      = 13
	agentSignResponse     = 14
	agentExtension        = 27
	agentExtensionFailure = 28
)

// Extension names.
const (
	extSessionBind = "session-bind@openssh.com"
	extPayload     = "payload@agent-sign.evanmroche.com"
	extCert        = "cert@agent-sign.evanmroche.com"
	extSignAny     = "sign-any@agent-sign.evanmroche.com"
	extCertAny     = "cert-any@agent-sign.evanmroche.com"
)

// Size limits.
const (
	maxPayload  = 1 << 20
	maxRemote   = 512
	maxObjects  = 512 << 10 // the git objects that come with one payload
	maxMsg      = maxPayload + maxObjects + 1024
	maxSignData = 64 << 10
	maxNames    = 8 // candidate names in one list
	maxNameList = maxNames * 33
	maxBinds    = 16
	maxSessID   = 128
	// maxKeyBlob caps one public key or signature blob. x/crypto accepts RSA up to 16384 bits, about 2 KiB.
	// The rest is room for a host certificate.
	maxKeyBlob = 16 << 10
	// maxBindBytes caps all binds of one connection, because each request carries them.
	maxBindBytes = 64 << 10
)

// Timing of the agent socket.
const (
	agentWriteWait = 10 * time.Second // a client must read a reply within this time
	expiryCheck    = time.Second      // how often a waiting request looks at the wall clock
	acceptBackoff  = time.Second      // the longest pause after a failed accept
	acceptLogEvery = time.Minute      // one log line for failed accepts in this time
)

// Refusal lines in the journal: at most logBurst per uid in each logWindow.
const (
	logBurst  = 10
	logWindow = 10 * time.Second
	noUID     = math.MaxUint32 // the kernel gave no uid
)

// agentState is the part of Server that only the agent socket uses. The zero value is
// ready to use. Server.mu guards everything but work and lookup.
type agentState struct {
	stopping  bool                 // Shutdown started: make no new requests
	logged    map[uint32]int       // refusal lines per uid in the current logWindow
	uidNotice map[uint32]time.Time // the last rate limit notice per uid
	// work counts the requests whose reply is not written yet, and the push goroutines.
	// Add to it only with mu held and stopping false.
	work sync.WaitGroup
	// lookup replaces caller.Get in a test. nil means caller.Get. Set it before the first connection.
	lookup func(*net.UnixConn) (caller.Info, error)
}

// agentConn is the state the relay keeps per agent connection.
type agentConn struct {
	caller    caller.Info
	binds     []Bind
	bindBytes int
	badBind   string        // why a session bind was refused, or ""
	gone      chan struct{} // closed when the client closes its side
	pending   bool
	made      string // the IDs of the request that this message made, until its reply is written
	approved  bool   // that request was approved
}

// ServeAgent accepts agent connections until the listener closes.
func (s *Server) ServeAgent(l net.Listener) error {
	return s.acceptLoop(l, "agent", s.handleAgentConn)
}

// acceptLoop runs handle for every connection until the listener closes. Any other accept
// error, such as too many open files, can go away again. It must not stop the relay, so the
// loop waits a little and tries again.
func (s *Server) acceptLoop(l net.Listener, name string, handle func(net.Conn)) error {
	var pause time.Duration
	var logged time.Time
	for {
		c, err := l.Accept()
		if errors.Is(err, net.ErrClosed) {
			return err
		}
		if err != nil {
			pause = min(max(2*pause, 5*time.Millisecond), acceptBackoff)
			if logged.IsZero() || time.Since(logged) >= acceptLogEvery {
				logged = time.Now()
				s.Log.Printf("%s: accept: %v. The relay tries again.", name, err)
			}
			time.Sleep(pause)
			continue
		}
		pause = 0
		go handle(c)
	}
}

// Shutdown ends the agent side before the process exits. It refuses new requests and fails
// the pending ones. Then it waits until every client has its reply, every request has its
// journal line, and every banner has its clear push, or until ctx ends. Call it before the
// HTTP server and the control socket stop.
func (s *Server) Shutdown(ctx context.Context) {
	s.mu.Lock()
	s.agent.stopping = true
	s.failAllLocked("relay stopped")
	s.mu.Unlock()
	done := make(chan struct{})
	go func() {
		s.agent.work.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-ctx.Done():
	}
}

func (s *Server) handleAgentConn(nc net.Conn) {
	defer nc.Close()
	uc, ok := nc.(*net.UnixConn)
	if !ok {
		return
	}
	// Refuse a caller whose credentials the kernel will not give.
	uid, err := caller.PeerUID(uc)
	if err != nil {
		s.logLimited(noUID, "agent: no caller credentials: %v", err)
		return
	}
	// Check the caps before the slower look at the caller's process, so a uid that is over
	// its own cap never takes a slot that another uid needs.
	if why := s.addConn(uid); why != "" {
		s.logLimited(uid, "agent: %s, refused uid=%d", why, uid)
		return
	}
	defer s.dropConn(uid)
	lookup := s.agent.lookup
	if lookup == nil {
		lookup = caller.Get
	}
	info, err := lookup(uc)
	if err != nil {
		s.logLimited(uid, "agent: no caller credentials: %v", err)
		return
	}
	st := &agentConn{caller: info, binds: []Bind{}, gone: make(chan struct{})}
	msgs := make(chan []byte)
	stop := make(chan struct{})
	defer close(stop)
	go st.read(nc, msgs, stop)
	for {
		// An idle connection is closed. The deadline covers only the wait for
		// the next message, so a request waiting for the phone is not cut.
		if err := nc.SetReadDeadline(time.Now().Add(s.agentIdle)); err != nil {
			return
		}
		msg, ok := <-msgs
		if !ok {
			return
		}
		if err := nc.SetReadDeadline(time.Time{}); err != nil {
			return
		}
		reply := s.handleAgentMsg(st, msg)
		// A client that does not read must not hold its slot. The wait for the phone is over
		// here, so it does not count.
		err := nc.SetWriteDeadline(time.Now().Add(min(agentWriteWait, s.agentIdle)))
		if err == nil {
			err = writeFrame(nc, reply)
		}
		s.replied(st, err)
		if err != nil {
			return
		}
	}
}

// read passes on one message at a time. It reads ahead by one message, so that it sees a
// client that leaves while its request waits for the phone, and loses nothing that the client
// sent early. It closes gone and msgs when the connection ends.
func (st *agentConn) read(nc net.Conn, msgs chan<- []byte, stop <-chan struct{}) {
	defer close(msgs)
	defer close(st.gone)
	for {
		msg, err := readFrame(nc)
		if err != nil {
			return
		}
		// The deadline was for this message. The next one may have to wait for the phone.
		if err := nc.SetReadDeadline(time.Time{}); err != nil {
			return
		}
		select {
		case msgs <- msg:
		case <-stop:
			return
		}
	}
}

// replied ends the request that the last message made, now that its reply is written.
func (s *Server) replied(st *agentConn, err error) {
	if st.made == "" {
		return
	}
	if err != nil && st.approved {
		s.Log.Printf("request id=%s approved, but the client did not get the reply: %v", st.made, err)
	}
	st.made = ""
	s.agent.work.Done()
}

// addConn counts a new agent connection of uid. It returns the reason when the connection is
// over the per-uid cap or the total cap.
func (s *Server) addConn(uid uint32) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.connsUID[uid] >= s.agentMaxUID {
		return "too many connections for uid"
	}
	if s.conns >= s.agentMax {
		return "too many connections in total"
	}
	s.conns++
	s.connsUID[uid]++
	return ""
}

func (s *Server) dropConn(uid uint32) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.conns--
	if s.connsUID[uid]--; s.connsUID[uid] <= 0 {
		delete(s.connsUID, uid)
	}
}

// logLimited writes a journal line that uid can cause without a request. After logBurst lines
// in a logWindow it only counts, and writes the count when the window ends. So one uid cannot
// push the lines of real requests out of the journal. Do not hold s.mu.
func (s *Server) logLimited(uid uint32, format string, args ...any) {
	s.mu.Lock()
	n, open := s.agent.logged[uid]
	if !open {
		if s.agent.logged == nil {
			s.agent.logged = map[uint32]int{}
		}
		time.AfterFunc(logWindow, func() { s.endLogWindow(uid) })
	}
	s.agent.logged[uid] = n + 1
	s.mu.Unlock()
	if n < logBurst {
		s.Log.Printf(format, args...)
	}
}

func (s *Server) endLogWindow(uid uint32) {
	s.mu.Lock()
	n := s.agent.logged[uid]
	delete(s.agent.logged, uid)
	s.mu.Unlock()
	if n > logBurst {
		s.Log.Printf("agent: left out %d more lines for uid=%d", n-logBurst, uid)
	}
}

// readFrame reads one length-prefixed agent message. A message over maxMsg
// ends the connection.
func readFrame(r io.Reader) ([]byte, error) {
	var lb [4]byte
	if _, err := io.ReadFull(r, lb[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(lb[:])
	if n == 0 || n > maxMsg {
		return nil, errors.New("agent: bad message length")
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(r, b); err != nil {
		return nil, err
	}
	return b, nil
}

func writeFrame(w io.Writer, b []byte) error {
	out := sshwire.AppendUint32(make([]byte, 0, 4+len(b)), uint32(len(b)))
	_, err := w.Write(append(out, b...))
	return err
}

var failure = []byte{agentFailure}
var success = []byte{agentSuccess}

func (s *Server) handleAgentMsg(st *agentConn, msg []byte) []byte {
	body := msg[1:]
	switch msg[0] {
	case agentRequestIDs:
		if len(body) != 0 {
			return failure
		}
		return s.identities()
	case agentSignRequest:
		r := sshwire.NewReader(body)
		keyBlob := r.String()
		data := r.String()
		flags := r.Uint32()
		if r.Done() != nil || len(data) > maxSignData {
			return failure
		}
		return s.sign(st, keyBlob, data, flags)
	case agentExtension:
		r := sshwire.NewReader(body)
		name := r.String()
		if r.Err() != nil {
			return failure
		}
		contents := body[4+len(name):]
		switch string(name) {
		case extSessionBind:
			return s.sessionBind(st, contents)
		case extPayload:
			return s.storePayload(st, contents)
		case extCert:
			return s.certify(st, contents)
		case extSignAny:
			return s.signAny(st, contents)
		case extCertAny:
			return s.certAny(st, contents)
		}
		// Unknown extensions get a plain FAILURE, as the design says.
		return failure
	}
	// Add, remove, lock, and every other message are refused.
	return failure
}

// identities lists every key of every paired device, sorted by name, or
// none when no device is paired. Key names are unique across devices.
func (s *Server) identities() []byte {
	s.mu.Lock()
	ds := s.devices
	s.mu.Unlock()
	var keys []pairedKey
	for _, d := range ds {
		keys = append(keys, d.keys...)
	}
	sort.Slice(keys, func(i, j int) bool { return keys[i].name < keys[j].name })
	out := sshwire.AppendUint32([]byte{agentIdentitiesAnswer}, uint32(len(keys)))
	for _, k := range keys {
		out = sshwire.AppendString(out, k.blob)
		out = sshwire.AppendString(out, []byte(k.comment))
	}
	return out
}

// parseSignature parses an SSH signature blob: string format, string blob.
// Trailing bytes are refused.
func parseSignature(b []byte) (*ssh.Signature, error) {
	r := sshwire.NewReader(b)
	format := r.String()
	blob := r.String()
	if err := r.Done(); err != nil {
		return nil, err
	}
	return &ssh.Signature{Format: string(format), Blob: append([]byte(nil), blob...)}, nil
}

// sessionBind stores a bind only when the host key's signature over the
// session ID verifies. After a refused bind the connection gets no more
// signatures, and its later binds are refused without a look. The phone would
// see an incomplete list of binds, for example without the one that says the
// agent was forwarded.
func (s *Server) sessionBind(st *agentConn, contents []byte) []byte {
	if st.badBind == "" {
		st.badBind = st.addBind(contents)
	}
	if st.badBind != "" {
		return failure
	}
	return success
}

// addBind checks and stores one bind. It returns the reason for a refusal, or "".
func (st *agentConn) addBind(contents []byte) string {
	r := sshwire.NewReader(contents)
	hostKey := r.String()
	sessID := r.String()
	sigBlob := r.String()
	fwd := r.Bool()
	if r.Done() != nil || len(sessID) == 0 || len(sessID) > maxSessID {
		return "malformed"
	}
	if len(st.binds) >= maxBinds {
		return "too many"
	}
	// Check the sizes before the work of parsing and verifying.
	size := len(hostKey) + len(sessID) + len(sigBlob)
	if len(hostKey) > maxKeyBlob || len(sigBlob) > maxKeyBlob || st.bindBytes+size > maxBindBytes {
		return "too large"
	}
	pub, err := ssh.ParsePublicKey(hostKey)
	if err != nil {
		return "bad host key"
	}
	sig, err := parseSignature(sigBlob)
	if err != nil {
		return "bad signature"
	}
	if err := pub.Verify(sessID, sig); err != nil {
		return "bad signature"
	}
	st.bindBytes += size
	enc := base64.StdEncoding
	st.binds = append(st.binds, Bind{
		HostKey:    enc.EncodeToString(hostKey),
		SessionID:  enc.EncodeToString(sessID),
		Signature:  enc.EncodeToString(sigBlob),
		Forwarding: fwd,
	})
	return ""
}

// storePayload keeps a git payload for the caller's uid, keyed by SHA-512,
// for 120 seconds. At most maxPayloadsUID per uid. The oldest goes first.
// An optional second string is the repo's remote, as the caller claims it.
// A remote that is too long or not clean text is dropped; the payload is kept.
// An optional third string holds git objects (design: "The files that a commit changes"). The
// relay does not look into them, and drops them when they are too large.
func (s *Server) storePayload(st *agentConn, contents []byte) []byte {
	r := sshwire.NewReader(contents)
	p := r.String()
	if r.Err() != nil || len(p) > maxPayload {
		return failure
	}
	var remote, objects []byte
	if r.Done() != nil {
		remote = r.String()
	}
	if r.Done() != nil {
		objects = r.String()
	}
	if r.Done() != nil {
		return failure
	}
	if len(objects) == 0 || len(objects) > maxObjects {
		objects = nil
	}
	now := s.Now().Round(0) // wall clock: a payload also ages while the machine sleeps
	sum := sha512.Sum512(p)
	s.mu.Lock()
	defer s.mu.Unlock()
	m := s.payloads[st.caller.UID]
	if m == nil {
		m = map[[sha512.Size]byte]payloadEntry{}
		s.payloads[st.caller.UID] = m
	}
	delete(m, sum)
	for len(m) >= maxPayloadsUID {
		delete(m, oldest(m, func(payloadEntry) bool { return true }))
	}
	if objects != nil {
		has := func(e payloadEntry) bool { return e.objects != nil }
		n := 0
		for _, e := range m {
			if has(e) {
				n++
			}
		}
		if n >= maxObjectsUID {
			h := oldest(m, has)
			e := m[h]
			e.objects = nil
			m[h] = e
		}
	}
	m[sum] = payloadEntry{data: append([]byte(nil), p...), remote: cleanRemote(remote), objects: bytes.Clone(objects), expires: now.Add(payloadKeep)}
	return success
}

// oldest returns the hash of the payload that ends first, of those that match. One must match.
func oldest(m map[[sha512.Size]byte]payloadEntry, match func(payloadEntry) bool) [sha512.Size]byte {
	var first [sha512.Size]byte
	var t time.Time
	for h, e := range m {
		if match(e) && (t.IsZero() || e.expires.Before(t)) {
			first, t = h, e.expires
		}
	}
	return first
}

// cleanRemote returns remote as text, or "" when it is too long, is not UTF-8, or holds a
// control or format character (a bidi override could make it read as another URL). The
// phone shows it as the VM's claim.
func cleanRemote(remote []byte) string {
	if len(remote) == 0 || len(remote) > maxRemote || !utf8.Valid(remote) {
		return ""
	}
	for _, c := range string(remote) {
		if unicode.IsControl(c) || unicode.Is(unicode.Cf, c) {
			return ""
		}
	}
	// A remote-helper address, such as gcrypt::https://user:token@host, can hide a password
	// that the wrapper did not remove.
	if helperRemote.Match(remote) {
		return ""
	}
	return string(remote)
}

var helperRemote = regexp.MustCompile(`^[A-Za-z0-9+.-]*::`)

// sshsigHash reads the hash from an sshsig signed-data blob. It returns nil
// unless the blob is well formed and uses sha512.
func sshsigHash(data []byte) []byte {
	if !bytes.HasPrefix(data, []byte("SSHSIG")) {
		return nil
	}
	r := sshwire.NewReader(data[6:])
	r.String() // namespace
	r.String() // reserved
	alg := r.String()
	h := r.String()
	if r.Done() != nil || string(alg) != "sha512" || len(h) != sha512.Size {
		return nil
	}
	return h
}

// sign creates a request, waits for the phone, and returns its signature or FAILURE.
func (s *Server) sign(st *agentConn, keyBlob, data []byte, flags uint32) []byte {
	// Only a paired key can be asked for.
	find := func(d *Device) *pairedKey { return d.findBlob(keyBlob) }
	sig, ok := s.submit(st, find, data, flags, false)
	if !ok {
		return failure
	}
	return sshwire.AppendString([]byte{agentSignResponse}, sig)
}

// certify handles cert@agent-sign.evanmroche.com: string key name, string public
// key blob. The phone signs an OpenSSH user certificate for the blob with the
// named key. The reply is SUCCESS followed by string certificate blob.
func (s *Server) certify(st *agentConn, contents []byte) []byte {
	r := sshwire.NewReader(contents)
	name := r.String()
	blob := r.String()
	if r.Done() != nil || len(blob) > maxKeyBlob {
		s.refuse(st, "bad cert request")
		return failure
	}
	// The key to certify must parse, and must not be a certificate itself.
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		s.refuse(st, "bad key to certify")
		return failure
	}
	if _, isCert := pub.(*ssh.Certificate); isCert {
		s.refuse(st, "key to certify is a certificate")
		return failure
	}
	find := func(d *Device) *pairedKey { return d.findName(string(name)) }
	cert, ok := s.submit(st, find, blob, 0, true)
	if !ok {
		return failure
	}
	return sshwire.AppendString([]byte{agentSuccess}, cert)
}

// certAny handles cert-any@agent-sign.evanmroche.com: string candidate key names
// ("yk-ca,ssh-ca"), string public key blob. It asks every device that holds a candidate
// at once, at most one key per device, and skips a device whose fresh presence report
// says the key cannot sign now. The first approval wins. The reply is SUCCESS, string key
// name, string certificate blob. A request that was made and then denied, expired, or
// failed answers EXTENSION_FAILURE, so the client does not ask again another way. A
// request that could not be made answers FAILURE.
func (s *Server) certAny(st *agentConn, contents []byte) []byte {
	r := sshwire.NewReader(contents)
	list := r.String()
	blob := r.String()
	if r.Done() != nil || len(list) == 0 || len(list) > maxNameList || len(blob) > maxKeyBlob {
		s.refuse(st, "bad cert-any request")
		return failure
	}
	pub, err := ssh.ParsePublicKey(blob)
	if err != nil {
		s.refuse(st, "bad key to certify")
		return failure
	}
	if _, isCert := pub.(*ssh.Certificate); isCert {
		s.refuse(st, "key to certify is a certificate")
		return failure
	}
	ts, why := s.anyTargets(string(list))
	if why != "" {
		s.refuse(st, why)
		return failure
	}
	cert, k, made, ok := s.submitGroup(st, ts, blob, 0, true)
	if !made {
		return failure
	}
	if !ok {
		return []byte{agentExtensionFailure}
	}
	out := sshwire.AppendString([]byte{agentSuccess}, []byte(k.name))
	return sshwire.AppendString(out, cert)
}

// anyTargets turns a candidate list into one target per device: the first candidate
// each device holds that it may be asked for now. why is set when there is none.
func (s *Server) anyTargets(list string) ([]target, string) {
	names := strings.Split(list, ",")
	if len(names) > maxNames {
		return nil, "too many candidates"
	}
	now := s.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	var ts []target
	seen := map[*Device]bool{}
	for _, n := range names {
		if !keyNameRE.MatchString(n) {
			continue
		}
		for _, d := range s.devices {
			k := d.findName(n)
			if k == nil || seen[d] || !s.mayAskLocked(d, n, now) {
				continue
			}
			seen[d] = true
			ts = append(ts, target{d, k})
		}
	}
	if len(ts) == 0 {
		return nil, "no candidate key can sign now"
	}
	return ts, ""
}

// refuse writes the journal line for a request refused before it was made.
func (s *Server) refuse(st *agentConn, why string) {
	c := st.caller
	s.logLimited(c.UID, "request id=- key=- user=%s uid=%d pid=%d exe=%q result=refused(%s) ms=0", c.User, c.UID, c.PID, c.Exe, why)
}

// target is one device and the key on it that a request asks for.
type target struct {
	d *Device
	k *pairedKey
}

// findTargetsLocked returns the device that holds the key find picks, as a one-item list, or nil.
func (s *Server) findTargetsLocked(find func(*Device) *pairedKey) []target {
	// Key names and blobs are unique across devices, so at most one matches.
	for _, d := range s.devices {
		if k := find(d); k != nil {
			return []target{{d, k}}
		}
	}
	return nil
}

// currentTargetsLocked returns ts with the current entry of each device, or nil when a device
// or its key is gone. A save of a token or a version makes a new entry for the same device.
func (s *Server) currentTargetsLocked(ts []target) []target {
	out := make([]target, len(ts))
	for i, t := range ts {
		d := s.currentDeviceLocked(t.d.tkRaw)
		if d == nil {
			return nil
		}
		k := d.findName(t.k.name)
		if k == nil || !bytes.Equal(k.blob, t.k.blob) {
			return nil
		}
		out[i] = target{d, k}
	}
	return out
}

// submit asks for one signature (or certificate) from the paired key that find picks.
func (s *Server) submit(st *agentConn, find func(*Device) *pairedKey, data []byte, flags uint32, cert bool) ([]byte, bool) {
	s.mu.Lock()
	ts := s.findTargetsLocked(find)
	none := len(s.devices) == 0
	s.mu.Unlock()
	if len(ts) == 0 {
		if none {
			s.refuse(st, "not paired")
		} else {
			s.refuse(st, "unknown key")
		}
		return nil, false
	}
	sig, _, _, ok := s.submitGroup(st, ts, data, flags, cert)
	return sig, ok
}

// submitGroup creates one request per target, pushes to each device, waits until one is
// approved or denied, or all end, and returns the approved signature (or certificate) blob
// with the key that made it. made is false when no request was made (a refusal). ok is false
// on any refusal, denial, expiry, or failure.
func (s *Server) submitGroup(st *agentConn, ts []target, data []byte, flags uint32, cert bool) (sig []byte, key *pairedKey, made, ok bool) {
	s.mu.Lock()
	start := s.Now()
	ts, why := s.admitGroupLocked(st, ts, start)
	if why != "" {
		s.mu.Unlock()
		s.refuse(st, why)
		return nil, nil, false, false
	}
	g := s.newGroupLocked(st, ts, data, flags, cert, start)
	pushes := s.planPushesLocked(ts, g, start)
	ids := make([]string, 0, len(g.members))
	for _, r := range g.members {
		ids = append(ids, r.ID)
	}
	st.pending, st.made, st.approved = true, strings.Join(ids, ","), false
	s.agent.work.Add(1 + len(pushes)) // replied and pushRequest take these off again
	s.mu.Unlock()

	pushCtx, endPushes := context.WithCancelCause(context.Background())
	for _, p := range pushes {
		go s.pushRequest(pushCtx, g, p, g.members[0].Expires)
	}
	s.waitGroup(st, g)

	s.mu.Lock()
	state, devices, keyName := g.outcomeLocked()
	for i, r := range g.members {
		if r == g.winner {
			sig, key = r.sig, ts[i].k
		}
	}
	st.pending = false
	st.approved = key != nil
	s.mu.Unlock()
	// Stop an alert push that is still on its way.
	if state == StateExpired {
		endPushes(errPushExpired)
	} else {
		endPushes(errPushEnded)
	}

	c := st.caller
	s.Log.Printf("request id=%s key=%s device=%q user=%s uid=%d pid=%d exe=%q result=%s ms=%d",
		st.made, keyName, devices, c.User, c.UID, c.PID, c.Exe, state, s.Now().Sub(start).Milliseconds())
	return sig, key, true, key != nil
}

// admitGroupLocked checks whether the client may make a request for ts now. It returns the
// targets with the current entries of their devices, or why it refuses the request.
func (s *Server) admitGroupLocked(st *agentConn, ts []target, now time.Time) ([]target, string) {
	if st.badBind != "" {
		return nil, "session bind refused before: " + st.badBind
	}
	if s.agent.stopping {
		return nil, "relay stopped"
	}
	if len(s.devices) == 0 {
		return nil, "not paired"
	}
	// The targets must still be paired: the list was made before this lock.
	if ts = s.currentTargetsLocked(ts); ts == nil {
		return nil, "unknown key"
	}
	// One pending request per connection.
	if st.pending {
		return nil, "connection busy"
	}
	// At most 3 pending requests per uid.
	if s.pendingForUIDLocked(st.caller.UID) >= maxPendingPerUID {
		return nil, "too many pending for uid"
	}
	// At most rate.max requests per window in total, and half of that per uid. A group counts once.
	return ts, s.rateAllowLocked(now, st.caller.UID)
}

// newGroupLocked makes one pending request per target. members[i] is the request for ts[i].
func (s *Server) newGroupLocked(st *agentConn, ts []target, data []byte, flags uint32, cert bool, start time.Time) *reqGroup {
	c := st.caller
	expires := start.Add(s.Timeout)
	g := &reqGroup{done: make(chan struct{})}
	// Any key can sign an sshsig blob, so look up a payload for every key.
	// A certificate request never carries a payload.
	var payload, remote, objects *string
	if h := sshsigHash(data); h != nil && !cert {
		if e, ok := s.payloads[c.UID][[sha512.Size]byte(h)]; ok && start.Before(e.expires) {
			v := base64.StdEncoding.EncodeToString(e.data)
			payload = &v
			if e.remote != "" {
				remote = &e.remote
			}
			if e.objects != nil {
				v := base64.StdEncoding.EncodeToString(e.objects)
				objects = &v
			}
		}
	}
	for _, t := range ts {
		var others []string
		for _, o := range ts {
			if o.d != t.d {
				others = append(others, o.d.Device)
			}
		}
		s.seq++
		r := &request{
			Request: Request{
				ID:        newID(),
				Relay:     s.cfg.Name,
				RK:        s.rk,
				State:     StatePending,
				Created:   start.Unix(),
				Expires:   int64(math.Ceil(float64(expires.UnixNano()) / 1e9)),
				Key:       t.k.name,
				Device:    t.d.Device,
				PublicKey: base64.StdEncoding.EncodeToString(t.k.blob),
				Data:      base64.StdEncoding.EncodeToString(data),
				Flags:     flags,
				Caller:    c,
				Binds:     append([]Bind{}, st.binds...),
				Payload:   payload,
				Remote:    remote,
				Others:    others,
				Objects:   objects,
			},
			seq:   s.seq,
			uid:   c.UID,
			pub:   t.k.pub,
			tk:    t.d.tkRaw,
			data:  append([]byte(nil), data...),
			cert:  cert,
			group: g,
		}
		g.members = append(g.members, r)
		s.reqs[r.ID] = r
	}
	return g
}

// planPushesLocked returns the alert pushes of a new group. A device whose owner is at it right
// now goes first. The others get their push after escalateAfter, unless the group has ended by
// then. With nobody active, all go at once.
func (s *Server) planPushesLocked(ts []target, g *reqGroup, now time.Time) []pushTo {
	if s.Push == nil {
		return nil
	}
	anyActive := false
	for _, t := range ts {
		if s.activeLocked(t.d, t.k.name, now) {
			anyActive = true
		}
	}
	var pushes []pushTo
	for i, t := range ts {
		if t.d.APNsToken == "" {
			continue
		}
		var delay time.Duration
		if anyActive && !s.activeLocked(t.d, t.k.name, now) {
			delay = s.escalateAfter
		}
		pushes = append(pushes, pushTo{t.d.Device, t.d.APNsEnv, t.d.APNsToken, t.d.notifyKey, g.members[i].ID, delay})
	}
	return pushes
}

// outcomeLocked describes the end of the group for the journal: its state, and the device and
// key that approved it, or else every device asked and the first key.
func (g *reqGroup) outcomeLocked() (state, devices, key string) {
	if w := g.winner; w != nil {
		return StateApproved, w.Device, w.Key
	}
	m := g.members[0]
	state = m.State
	if m.State != StateExpired && m.Result != nil {
		state += "(" + *m.Result + ")"
	}
	names := make([]string, 0, len(g.members))
	for _, r := range g.members {
		names = append(names, r.Device)
		if r.State == StateDenied {
			state = StateDenied
		}
	}
	return state, strings.Join(names, ","), m.Key
}

// waitGroup waits until the group ends. It ends the group itself when the time is over or
// when the client goes away.
func (s *Server) waitGroup(st *agentConn, g *reqGroup) {
	end := func(state, result string) {
		s.mu.Lock()
		defer s.mu.Unlock()
		// An answer that came first stays: finishLocked changes only pending requests.
		for _, r := range g.members {
			s.finishLocked(r, state, result, nil)
		}
	}
	timeout := time.NewTimer(s.Timeout)
	defer timeout.Stop()
	// The timer stops while the machine sleeps. The published expiry time does not.
	wall := time.NewTicker(expiryCheck)
	defer wall.Stop()
	for {
		select {
		case <-g.done:
			return
		case <-timeout.C:
			end(StateExpired, resultExpired)
			return
		case <-st.gone:
			end(StateFailed, "client went away")
			return
		case <-wall.C:
			s.mu.Lock()
			s.expireLocked(s.Now())
			s.mu.Unlock()
		}
	}
}

// pushTo is one alert push a request sends.
type pushTo struct {
	device     string
	env, token string
	notifyKey  []byte // nil: the app is from before the sealed push
	id         string
	delay      time.Duration
}

// notification makes the push of the request in p. op is what the sealed form says.
func (s *Server) notification(p pushTo, op string, expires int64) (apns.Notification, error) {
	n := apns.Notification{ID: p.id, RK: s.rk, RelayName: s.cfg.Name, Expires: expires}
	var err error
	if p.notifyKey != nil {
		n.Blob, err = pushwire.Seal(p.notifyKey, pushwire.Message{Op: op, RID: p.id, RK: s.rk, Exp: expires})
	}
	return n, err
}

// Why the context of an alert push ended.
var (
	errPushEnded   = errors.New("the request ended")
	errPushExpired = errors.New("no answer from APNs before the request expired")
)

// pushRequest sends the alert push of one request, and the clear push when the group has
// ended: answered here or elsewhere, denied, failed, or expired. One goroutine does both, so
// the clear push never goes out before the alert. A device that got no alert gets no clear push.
// ctx ends with the group.
func (s *Server) pushRequest(ctx context.Context, g *reqGroup, p pushTo, expires int64) {
	defer s.agent.work.Done()
	if p.delay > 0 {
		select {
		case <-g.done:
		case <-time.After(p.delay):
		}
	}
	// Both can be ready above, so look again.
	select {
	case <-g.done:
		return
	default:
	}
	n, err := s.notification(p, pushwire.OpNew, expires)
	if err != nil {
		s.Log.Printf("push id=%s device=%q: %v", p.id, p.device, err)
		return
	}
	err, known := pushResult(ctx, s.Push.Send(ctx, p.env, p.token, n))
	if err != nil {
		s.Log.Printf("push id=%s device=%q: %v", p.id, p.device, err)
	}
	if known {
		s.notePush(p, err)
	}

	// Even after an error: APNs may still deliver the alert.
	<-g.done
	cctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	if n, err = s.notification(p, pushwire.OpEnd, expires); err == nil {
		err = s.Push.Clear(cctx, p.env, p.token, n)
	}
	if err != nil {
		s.Log.Printf("clear push id=%s device=%q: %v", p.id, p.device, err)
		if errors.Is(err, apns.ErrUnregistered) {
			s.notePush(p, err)
		}
	}
}

// pushResult reads the result of an alert push. known is false when the push was stopped
// because its request ended, which says nothing about APNs. A push that got no answer until
// the request expired is a failure.
func pushResult(ctx context.Context, err error) (result error, known bool) {
	if err == nil || ctx.Err() == nil || errors.Is(err, apns.ErrUnregistered) {
		return err, true
	}
	if errors.Is(context.Cause(ctx), errPushExpired) {
		return fmt.Errorf("%w: %v", errPushExpired, err), true
	}
	return nil, false
}

// signAny handles sign-any@agent-sign.evanmroche.com: string candidate key names ("yk-git,git"),
// string data, uint32 flags. The data must be an sshsig blob, which any key may sign. The
// relay asks every device that holds a candidate at once, at most one key per device, and
// skips a device whose fresh presence report says the key cannot sign now. The first
// approval wins. The reply is SUCCESS, string key name, string public key blob, string
// signature blob. A request that was made and then denied, expired, or failed answers
// EXTENSION_FAILURE, so the client knows not to ask again another way. A request that could
// not be made answers FAILURE.
func (s *Server) signAny(st *agentConn, contents []byte) []byte {
	r := sshwire.NewReader(contents)
	list := r.String()
	data := r.String()
	flags := r.Uint32()
	if r.Done() != nil || len(list) == 0 || len(list) > maxNameList || len(data) > maxSignData {
		s.refuse(st, "bad sign-any request")
		return failure
	}
	if sshsigHash(data) == nil {
		s.refuse(st, "sign-any data is not an sshsig blob")
		return failure
	}
	ts, why := s.anyTargets(string(list))
	if why != "" {
		s.refuse(st, why)
		return failure
	}
	sig, k, made, ok := s.submitGroup(st, ts, data, flags, false)
	if !made {
		return failure
	}
	if !ok {
		return []byte{agentExtensionFailure}
	}
	out := sshwire.AppendString([]byte{agentSuccess}, []byte(k.name))
	out = sshwire.AppendString(out, k.blob)
	return sshwire.AppendString(out, sig)
}
