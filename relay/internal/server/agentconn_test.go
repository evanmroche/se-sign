package server

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/crypto/ssh"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/caller"
	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

func signMsg(pub ssh.PublicKey, data []byte) []byte {
	m := sshwire.AppendString([]byte{agentSignRequest}, pub.Marshal())
	return sshwire.AppendUint32(sshwire.AppendString(m, data), 0)
}

// sendFrame writes one agent message on c and does not read the reply.
func sendFrame(t *testing.T, c net.Conn, msg []byte) {
	t.Helper()
	if err := writeFrame(c, msg); err != nil {
		t.Fatal(err)
	}
}

func recvFrame(t *testing.T, c net.Conn) []byte {
	t.Helper()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	b, err := readFrame(c)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// eventually waits until ok returns true.
func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); !ok(); time.Sleep(5 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("not in time: %s", what)
		}
	}
}

// movableClock makes the relay's clock movable. Call it before any request.
func movableClock(h *harness) *atomic.Int64 {
	var off atomic.Int64
	h.s.mu.Lock()
	h.s.Now = func() time.Time { return time.Now().Add(time.Duration(off.Load())) }
	h.s.mu.Unlock()
	return &off
}

func TestClientLeavesWhilePending(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	var conns []net.Conn
	for i := 0; i < maxPendingPerUID; i++ {
		c := dialAgent(t, h.sock)
		sendFrame(t, c, signMsg(h.loginPub, []byte{byte(i)}))
		conns = append(conns, c)
	}
	rs := h.waitPending(maxPendingPerUID)
	for _, c := range conns {
		c.Close()
	}
	eventually(t, "the requests end", func() bool { return h.s.PendingCount() == 0 })
	got := h.get(rs[0].ID)
	if got.State != StateFailed || got.Result == nil || *got.Result != "client went away" {
		t.Fatalf("request after the client left: %+v", got)
	}
	// A late approval is refused, and the slots are free for a live client.
	if st, _ := h.answer(rs[0].ID, true, sigBlob(t, h.login, []byte{0})); st != 409 {
		t.Fatalf("approval for nobody: %d", st)
	}
	ch := asyncSign(h.client(), h.loginPub, []byte("live"))
	r := h.waitPending(1)[0]
	h.answer(r.ID, true, sigBlob(t, h.login, []byte("live")))
	if res := waitResult(t, ch); res.err != nil {
		t.Fatal(res.err)
	}
	if !strings.Contains(h.logs.String(), "result=failed(client went away)") {
		t.Fatalf("no journal line:\n%s", h.logs.String())
	}
}

// A client may send its next message before it has the reply to the first one.
func TestEarlyMessageIsKept(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	c := dialAgent(t, h.sock)
	data := []byte("first")
	sendFrame(t, c, signMsg(h.loginPub, data))
	sendFrame(t, c, []byte{agentRequestIDs})
	r := h.waitPending(1)[0]
	time.Sleep(50 * time.Millisecond)
	if st, b := h.answer(r.ID, true, sigBlob(t, h.login, data)); st != 200 {
		t.Fatalf("answer: %d %s", st, b)
	}
	if b := recvFrame(t, c); b[0] != agentSignResponse {
		t.Fatalf("first reply %x", b)
	}
	if b := recvFrame(t, c); b[0] != agentIdentitiesAnswer {
		t.Fatalf("second reply %x", b)
	}
}

// unixPair returns both ends of one connection.
func unixPair(t *testing.T) (client net.Conn, relay *net.UnixConn) {
	t.Helper()
	sock := filepath.Join(shortDir(t), "s")
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	client = dialAgent(t, sock)
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	return client, c.(*net.UnixConn)
}

func TestApprovedReplyNotDelivered(t *testing.T) {
	for _, approve := range []bool{true, false} {
		h := newHarness(t, nil)
		h.pair()
		c, relay := unixPair(t)
		go h.s.handleAgentConn(relay)
		data := []byte("lost")
		sendFrame(t, c, signMsg(h.loginPub, data))
		r := h.waitPending(1)[0]
		// The relay cannot write any more, but it still sees an open client. This end is the
		// relay's own, because macOS does not fail a write to a client that only stopped reading.
		if err := relay.CloseWrite(); err != nil {
			t.Fatal(err)
		}
		sig := ""
		if approve {
			sig = sigBlob(t, h.login, data)
		}
		if st, b := h.answer(r.ID, approve, sig); st != 200 {
			t.Fatalf("answer: %d %s", st, b)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		h.s.Shutdown(ctx)
		cancel()
		line := "request id=" + r.ID + " approved, but the client did not get the reply: "
		if got := strings.Contains(h.logs.String(), line); got != approve {
			t.Errorf("approve %v: line %v:\n%s", approve, got, h.logs.String())
		}
	}
}

func TestClientThatDoesNotReadIsClosed(t *testing.T) {
	h := newHarness(t, nil)
	h.s.mu.Lock()
	h.s.agentIdle = 200 * time.Millisecond
	h.s.mu.Unlock()
	h.pair()
	c := dialAgent(t, h.sock)
	go func() {
		for writeFrame(c, []byte{agentRequestIDs}) == nil {
		}
	}()
	open := func() int { h.s.mu.Lock(); defer h.s.mu.Unlock(); return h.s.conns }
	eventually(t, "the connection opens", func() bool { return open() == 1 })
	eventually(t, "the relay closes the connection", func() bool { return open() == 0 })
}

func TestOwnCapComesBeforeTotalCap(t *testing.T) {
	h := newHarness(t, nil)
	for i := 0; i < maxAgentConnsUID; i++ {
		if why := h.s.addConn(1); why != "" {
			t.Fatal(why)
		}
	}
	// A refused connection takes no total slot.
	for i := 0; i < 100; i++ {
		if why := h.s.addConn(1); why != "too many connections for uid" {
			t.Fatalf("got %q", why)
		}
	}
	if h.s.conns != maxAgentConnsUID {
		t.Fatalf("total %d", h.s.conns)
	}
	if why := h.s.addConn(2); why != "" {
		t.Fatalf("other uid: %s", why)
	}
}

// A connection over a cap is closed before the slower look at the caller's process.
func TestCapsComeBeforeTheCallerLookup(t *testing.T) {
	for name, limit := range map[string]func(*Server){
		"uid":   func(s *Server) { s.agentMaxUID = 1 },
		"total": func(s *Server) { s.agentMax = 1 },
	} {
		h := newHarness(t, nil)
		var looks atomic.Int32
		h.s.mu.Lock()
		limit(h.s)
		h.s.agent.lookup = func(c *net.UnixConn) (caller.Info, error) {
			looks.Add(1)
			return caller.Get(c)
		}
		h.s.mu.Unlock()
		if !answers(dialAgent(t, h.sock)) {
			t.Fatalf("%s: no answer", name)
		}
		for i := 0; i < 3; i++ {
			if !closedByRelay(dialAgent(t, h.sock)) {
				t.Fatalf("%s: connection over the cap was not closed", name)
			}
		}
		if n := looks.Load(); n != 1 {
			t.Errorf("%s: %d lookups, want 1", name, n)
		}
	}
}

func TestRefusedRequestLinesAreLimited(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	other, _ := ssh.NewPublicKey(&p256(t).PublicKey)
	c := dialAgent(t, h.sock)
	for i := 0; i < logBurst+5; i++ {
		sendFrame(t, c, signMsg(other, []byte("x")))
		if b := recvFrame(t, c); !bytes.Equal(b, failure) {
			t.Fatalf("reply %x", b)
		}
	}
	if n := strings.Count(h.logs.String(), "result=refused(unknown key)"); n != logBurst {
		t.Fatalf("%d lines, want %d", n, logBurst)
	}
}

func TestRefusalLinesAreLimited(t *testing.T) {
	h := newHarness(t, nil)
	for i := 0; i < logBurst+25; i++ {
		h.s.logLimited(7, "flood")
	}
	h.s.logLimited(8, "other uid")
	got := h.logs.String()
	if n := strings.Count(got, "flood"); n != logBurst {
		t.Fatalf("%d lines, want %d", n, logBurst)
	}
	if !strings.Contains(got, "other uid") {
		t.Fatal("one uid hid the line of another")
	}
	h.s.endLogWindow(7)
	if !strings.Contains(h.logs.String(), "left out 25 more lines for uid=7") {
		t.Fatalf("no count:\n%s", h.logs.String())
	}
	h.s.logLimited(7, "after")
	if !strings.Contains(h.logs.String(), "after") {
		t.Fatal("no line in the next window")
	}
}

// failingListener fails a few times, as when the process has no free descriptors.
type failingListener struct {
	net.Listener
	fails atomic.Int32
}

func (l *failingListener) Accept() (net.Conn, error) {
	if l.fails.Add(-1) >= 0 {
		return nil, &net.OpError{Op: "accept", Err: syscall.EMFILE}
	}
	return l.Listener.Accept()
}

func TestAgentAcceptErrorIsRetried(t *testing.T) {
	h := newHarness(t, nil)
	sock := shortDir(t) + "/a.sock"
	l, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	fl := &failingListener{Listener: l}
	fl.fails.Store(4)
	ended := make(chan error, 1)
	go func() { ended <- h.s.ServeAgent(fl) }()
	if !answers(dialAgent(t, sock)) {
		t.Fatal("no answer after the failed accepts")
	}
	if n := strings.Count(h.logs.String(), "agent: accept:"); n != 1 {
		t.Fatalf("%d log lines, want 1", n)
	}
	l.Close()
	select {
	case err := <-ended:
		if !errors.Is(err, net.ErrClosed) {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the loop did not end with its listener")
	}
}

func TestExpiryFollowsTheWallClock(t *testing.T) {
	h := newHarness(t, nil)
	off := movableClock(h)
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("w"))
	r := h.waitPending(1)[0]
	// The machine slept: the wall clock moved, the relay's timer did not.
	off.Store(int64(30 * time.Second))
	if len(h.pending()) != 0 {
		t.Fatal("an expired request is still listed")
	}
	if got := h.get(r.ID); got.State != StateExpired || got.Result == nil || *got.Result != resultExpired {
		t.Fatalf("state: %+v", got)
	}
	if st, _ := h.answer(r.ID, true, sigBlob(t, h.login, []byte("w"))); st != 409 {
		t.Fatalf("answer after expires: %d", st)
	}
	if waitResult(t, ch).err == nil {
		t.Fatal("the client got a signature")
	}
}

// The waiting client sees the expiry even when no other call looks at the request.
func TestWaitingClientSeesWallClockExpiry(t *testing.T) {
	h := newHarness(t, nil)
	h.s.Timeout = 30 * time.Second
	off := movableClock(h)
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("w"))
	h.waitPending(1)
	off.Store(int64(time.Minute))
	if waitResult(t, ch).err == nil {
		t.Fatal("the client got a signature")
	}
}

// A Mac relay sleeps. The window of the rate limit ends in that time too, and so does the
// quiet time after a notice.
func TestRateWindowCountsSleep(t *testing.T) {
	h := newHarness(t, nil)
	notes := make(chan string, 4)
	h.s.Notify = func(m string) { notes <- m }
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	fill := func(when string, now time.Time) {
		t.Helper()
		for i := 0; i < h.s.rateMaxUID(); i++ {
			if why := h.s.rateAllowLocked(now, 1); why != "" {
				t.Fatalf("%s, request %d: %s", when, i+1, why)
			}
		}
		if h.s.rateAllowLocked(now, 1) == "" {
			t.Fatalf("%s: no limit", when)
		}
		select {
		case <-notes:
		case <-time.After(2 * time.Second):
			t.Fatalf("%s: no notice", when)
		}
	}
	fill("before", time.Now())
	fill("after a sleep", afterSleep(t, 8*time.Hour))
	// The clock was wrong and goes back.
	fill("after the clock went back", time.Now())
	// A small step back must not empty the window.
	if h.s.rateAllowLocked(time.Now().Add(-time.Second), 1) == "" {
		t.Fatal("a small step back ended the limit")
	}
}

// afterSleep is the time on a machine that slept for d: the wall time is ahead by d and the
// monotonic reading is not. Only the runtime can make such a time, so this writes the seconds
// in the wall word, which starts at bit 30.
func afterSleep(t *testing.T, d time.Duration) time.Time {
	t.Helper()
	before := time.Now()
	n := before
	*(*uint64)(unsafe.Pointer(&n)) += uint64(d/time.Second) << 30
	if n.Sub(before) != 0 || n.Round(0).Sub(before.Round(0)) != d {
		t.Skip("the layout of time.Time changed")
	}
	return n
}

func TestRateNoticePerUID(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.Rate.Max = 4 })
	notes := make(chan string, 10)
	h.s.Notify = func(m string) { notes <- m }
	now := time.Now()
	ask := func(uid uint32, n int) {
		h.s.mu.Lock()
		defer h.s.mu.Unlock()
		for i := 0; i < n; i++ {
			h.s.rateAllowLocked(now, uid)
		}
	}
	want := func(part string) {
		t.Helper()
		select {
		case m := <-notes:
			if !strings.Contains(m, part) {
				t.Fatalf("notice %q, want %q", m, part)
			}
		case <-time.After(2 * time.Second):
			t.Fatalf("no notice with %q", part)
		}
	}
	ask(1001, 50)
	want("uid 1001")
	ask(1002, 50)
	want("uid 1002")
	// The total cap still has its own notice.
	ask(1003, 1)
	want("more than the allowed requests")
	now = now.Add(h.s.rateWindow)
	ask(1001, 50)
	want("uid 1001")
	select {
	case m := <-notes:
		t.Fatalf("one notice too many: %q", m)
	case <-time.After(50 * time.Millisecond):
	}
}

// heldPusher holds an alert until its context ends or free closes.
type heldPusher struct {
	mu     sync.Mutex
	events []string
	begun  chan struct{}
	free   chan struct{}
}

func (p *heldPusher) add(e string) { p.mu.Lock(); p.events = append(p.events, e); p.mu.Unlock() }
func (p *heldPusher) list() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return strings.Join(p.events, " ")
}

func (*heldPusher) HasKey(string) bool { return true }

func (p *heldPusher) Send(ctx context.Context, env, token string, n apns.Notification) error {
	close(p.begun)
	select {
	case <-ctx.Done():
		time.Sleep(50 * time.Millisecond)
		p.add("stopped")
		return ctx.Err()
	case <-p.free:
		p.add("sent")
		return nil
	}
}

func (p *heldPusher) Clear(ctx context.Context, env, token string, n apns.Notification) error {
	p.add("clear")
	return nil
}

func TestAlertStopsBeforeTheClear(t *testing.T) {
	h := newHarness(t, nil)
	p := &heldPusher{begun: make(chan struct{}), free: make(chan struct{})}
	h.s.Push = p
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("p"))
	r := h.waitPending(1)[0]
	<-p.begun
	start := time.Now()
	h.answer(r.ID, false, "")
	waitResult(t, ch)
	if d := time.Since(start); d > time.Second {
		t.Fatalf("the client waited %v for the push", d)
	}
	eventually(t, "the clear push", func() bool { return strings.Contains(p.list(), "clear") })
	if got := p.list(); got != "stopped clear" {
		t.Fatalf("order %q", got)
	}
	if strings.Contains(h.logs.String(), "push id=") {
		t.Fatalf("a stopped push was logged as a failure:\n%s", h.logs.String())
	}
}

func TestClearWaitsForTheEnd(t *testing.T) {
	h := newHarness(t, nil)
	fp := &fakePusher{ch: make(chan string, 4)}
	h.s.Push = fp
	h.pair()
	ch := asyncSign(h.client(), h.loginPub, []byte("p"))
	r := h.waitPending(1)[0]
	if !pushFor(fp, r.ID, 2*time.Second) {
		t.Fatal("no alert")
	}
	if pushFor(fp, "clear ", 200*time.Millisecond) {
		t.Fatal("clear push for a request that is still pending")
	}
	h.answer(r.ID, false, "")
	waitResult(t, ch)
	if !pushFor(fp, "clear ", 2*time.Second) {
		t.Fatal("no clear push")
	}
}

func TestPushResult(t *testing.T) {
	live := context.Background()
	over := func(cause error) context.Context {
		ctx, cancel := context.WithCancelCause(context.Background())
		cancel(cause)
		return ctx
	}
	bad := errors.New("apns: status 500")
	for name, c := range map[string]struct {
		ctx   context.Context
		err   error
		want  error
		known bool
	}{
		"sent":                     {live, nil, nil, true},
		"sent just before":         {over(errPushEnded), nil, nil, true},
		"failed":                   {live, bad, bad, true},
		"stopped by an answer":     {over(errPushEnded), context.Canceled, nil, false},
		"no answer until expiry":   {over(errPushExpired), context.Canceled, errPushExpired, true},
		"dead token, request over": {over(errPushEnded), apns.ErrUnregistered, apns.ErrUnregistered, true},
	} {
		got, known := pushResult(c.ctx, c.err)
		if known != c.known || !errors.Is(got, c.want) || errors.Is(got, context.Canceled) {
			t.Errorf("%s: %v %v", name, got, known)
		}
	}
}

// The answer to a push can come after the device posted a new token. It must not end push to
// the new one, or count as its failure.
func TestPushResultOfAnOldTokenIsDropped(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	old := pushTo{device: "16 Pro", env: "development", token: "abcd"}
	post := func(token, env string) {
		t.Helper()
		if st, _ := h.do("POST", "/v1/token", []byte(`{"apns_token":"`+token+`","apns_env":"`+env+`"}`)); st != 200 {
			t.Fatal("token")
		}
	}
	for _, now := range []pushTo{{token: "beef", env: "development"}, {token: "abcd", env: "production"}} {
		post(now.token, now.env)
		for _, err := range []error{apns.ErrUnregistered, errors.New("status 500"), nil} {
			h.s.notePush(old, err)
		}
		if i := h.s.Devices()[0]; !i.Push || i.PushOK != nil || len(h.s.Problems()) != 0 {
			t.Fatalf("token %s, %s: %+v", now.token, now.env, i)
		}
	}
	// The result for the token the device has does count.
	post(old.token, old.env)
	h.s.notePush(old, apns.ErrUnregistered)
	if i := h.s.Devices()[0]; i.Push {
		t.Fatalf("the dead token stayed: %+v", i)
	}
}

// The same with both at once: whatever comes first, the new token stays.
func TestNewTokenSurvivesALateResult(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	from := phoneCall{dev: h.s.devices[0], time: time.Now().Unix()}
	for i := 0; i < 300; i++ {
		h.s.setToken(from, tokenBody{APNsToken: "aa", APNsEnv: "development"})
		var wg sync.WaitGroup
		wg.Go(func() { h.s.notePush(pushTo{device: "16 Pro", env: "development", token: "aa"}, apns.ErrUnregistered) })
		wg.Go(func() { h.s.setToken(from, tokenBody{APNsToken: "bb", APNsEnv: "development"}) })
		wg.Wait()
		if got := h.s.devices[0].APNsToken; got != "bb" {
			t.Fatalf("round %d: token %q", i, got)
		}
	}
}

// A token, a key set, or an auth mark can be saved while a request is made. The device is the
// same one, so the request goes on.
func TestRequestSurvivesASavedEntry(t *testing.T) {
	h, phone, _ := pairTwo(t)
	h.s.Timeout = 10 * time.Millisecond
	ts, why := h.s.anyTargets("yk-git,git")
	if why != "" || len(ts) != 2 {
		t.Fatalf("%d targets, %q", len(ts), why)
	}
	if st, _ := h.doAs(phone, "POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"development"}`)); st != 200 {
		t.Fatal("token")
	}
	ask := func() bool {
		st := &agentConn{gone: make(chan struct{})}
		_, _, made, _ := h.s.submitGroup(st, ts, []byte("x"), 0, false)
		h.s.replied(st, nil)
		return made
	}
	if !ask() {
		t.Fatalf("refused:\n%s", h.logs.String())
	}
	// The same key name with another key is not the key that the client asked for.
	phone.keys["git"] = p256(t)
	if st, _ := h.updateKeys(phone); st != 200 {
		t.Fatal("keys")
	}
	if ask() {
		t.Fatal("a request for a replaced key was made")
	}
	if err := h.s.UnpairDevice("iphone"); err != nil {
		t.Fatal(err)
	}
	if ask() {
		t.Fatal("a request for an unpaired device was made")
	}
}

func TestShutdownEndsPendingRequests(t *testing.T) {
	h := newHarness(t, nil)
	fp := &fakePusher{ch: make(chan string, 16)}
	h.s.Push = fp
	h.pair()
	c := dialAgent(t, h.sock)
	sendFrame(t, c, signMsg(h.loginPub, []byte("s")))
	r := h.waitPending(1)[0]
	if !pushFor(fp, r.ID, 2*time.Second) {
		t.Fatal("no alert")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	h.s.Shutdown(ctx)
	if ctx.Err() != nil {
		t.Fatal("Shutdown did not finish by itself")
	}
	// Everything is done when Shutdown returns: the reply, the line, and the clear push.
	if !strings.Contains(h.logs.String(), "id="+r.ID) || !strings.Contains(h.logs.String(), "result=failed(relay stopped)") {
		t.Fatalf("no journal line:\n%s", h.logs.String())
	}
	select {
	case got := <-fp.ch:
		if !strings.HasPrefix(got, "clear ") || !strings.Contains(got, r.ID) {
			t.Fatalf("push %q", got)
		}
	default:
		t.Fatal("no clear push")
	}
	if b := recvFrame(t, c); !bytes.Equal(b, failure) {
		t.Fatalf("reply %x", b)
	}
	// A new request is refused at once.
	if b := h.rawAgent(signMsg(h.loginPub, []byte("n"))); !bytes.Equal(b, failure) {
		t.Fatalf("after Shutdown: %x", b)
	}
	if h.s.PendingCount() != 0 {
		t.Fatal("a request was made after Shutdown")
	}
}

func TestShutdownStopsAtItsDeadline(t *testing.T) {
	h := newHarness(t, nil)
	h.s.agent.work.Add(1)
	defer h.s.agent.work.Done()
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	h.s.Shutdown(ctx)
	if time.Since(start) > 2*time.Second {
		t.Fatal("Shutdown waited past its deadline")
	}
}

func TestReadFrameLimits(t *testing.T) {
	frame := func(n uint32, body int) io.Reader {
		return bytes.NewReader(append(sshwire.AppendUint32(nil, n), make([]byte, body)...))
	}
	if b, err := readFrame(frame(maxMsg, maxMsg)); err != nil || len(b) != maxMsg {
		t.Fatalf("largest message: %v", err)
	}
	for name, r := range map[string]io.Reader{"empty": frame(0, 0), "too large": frame(maxMsg+1, maxMsg+1), "short": frame(9, 8)} {
		if _, err := readFrame(r); err == nil {
			t.Errorf("%s message accepted", name)
		}
	}
}

func TestSignDataLimit(t *testing.T) {
	h := newHarness(t, nil)
	h.s.Timeout = 50 * time.Millisecond
	h.pair()
	h.rawAgent(signMsg(h.loginPub, make([]byte, maxSignData)))
	if n := len(h.s.reqs); n != 1 {
		t.Fatalf("data at the limit made %d requests", n)
	}
	if b := h.rawAgent(signMsg(h.loginPub, make([]byte, maxSignData+1))); !bytes.Equal(b, failure) || len(h.s.reqs) != 1 {
		t.Fatalf("data over the limit: %x", b)
	}
}

func TestPayloadLimits(t *testing.T) {
	h := newHarness(t, nil)
	off := movableClock(h)
	h.pair()
	c := h.client()
	put := func(p string) {
		if _, err := c.Extension(extPayload, sshwire.AppendString(nil, []byte(p))); err != nil {
			t.Fatal(err)
		}
	}
	has := func(p string) bool {
		data := sshsigData([]byte(p))
		ch := asyncSign(c, h.gitPub, data)
		r := h.waitPending(1)[0]
		h.answer(r.ID, false, "")
		waitResult(t, ch)
		return r.Payload != nil
	}
	put("old")
	off.Store(int64(payloadKeep - 5*time.Second))
	if !has("old") {
		t.Fatal("the payload went too early")
	}
	off.Store(int64(payloadKeep + time.Second))
	// The phone's clock is not the point here, so ask the relay itself.
	h.s.Sweep()
	if len(h.s.payloads) != 0 {
		t.Fatal("the payload stayed past its time")
	}
	off.Store(0)
	for i := 0; i <= maxPayloadsUID; i++ {
		off.Store(int64(i) * int64(time.Millisecond) * 10)
		put(strings.Repeat("x", i+1))
	}
	h.s.mu.Lock()
	for uid, m := range h.s.payloads {
		if len(m) != maxPayloadsUID {
			t.Errorf("uid %d holds %d payloads", uid, len(m))
		}
	}
	h.s.mu.Unlock()
	if has("x") || !has("xx") {
		t.Fatal("the oldest payload was not the one that went")
	}
}
