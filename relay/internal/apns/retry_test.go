package apns

import (
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unsafe"
)

// answer is one reply of the fake APNs.
type answer struct {
	status     int
	reason     string
	retryAfter string
}

// fakeAPNs answers the pushes with the given answers in turn, then with 200. tokens returns
// the JWT of each push it got.
func fakeAPNs(t *testing.T, answers ...answer) (c *Client, tokens func() []string) {
	t.Helper()
	var mu sync.Mutex
	var got []string
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		n := len(got)
		got = append(got, r.Header.Get("authorization"))
		mu.Unlock()
		if n >= len(answers) {
			return
		}
		if a := answers[n]; a.status != 0 {
			if a.retryAfter != "" {
				w.Header().Set("Retry-After", a.retryAfter)
			}
			w.WriteHeader(a.status)
			io.WriteString(w, `{"reason":"`+a.reason+`"}`)
		}
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	t.Cleanup(srv.Close)
	c = New(testKey(t), "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	c.HTTP = srv.Client()
	return c, func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), got...)
	}
}

func push(c *Client, limit time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), limit)
	defer cancel()
	return c.Send(ctx, "development", "deadbeef", Notification{ID: "id"})
}

func repeat(a answer, n int) []answer {
	out := make([]answer, n)
	for i := range out {
		out[i] = a
	}
	return out
}

// silentProxy forwards TCP to addr. After kill, the connections that are open then stay open
// but carry nothing, as after a network change. New connections work.
func silentProxy(t *testing.T, addr string) (proxy string, kill func(), conns func() int) {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var mu sync.Mutex
	var all []net.Conn
	var dead []*atomic.Bool
	t.Cleanup(func() {
		l.Close()
		mu.Lock()
		defer mu.Unlock()
		for _, c := range all {
			c.Close()
		}
	})
	go func() {
		for {
			a, err := l.Accept()
			if err != nil {
				return
			}
			b, err := net.Dial("tcp", addr)
			if err != nil {
				a.Close()
				return
			}
			silent := &atomic.Bool{}
			mu.Lock()
			all, dead = append(all, a, b), append(dead, silent)
			mu.Unlock()
			forward := func(dst, src net.Conn) {
				defer dst.Close()
				buf := make([]byte, 32<<10)
				for {
					n, err := src.Read(buf)
					if err != nil {
						return
					}
					if !silent.Load() {
						dst.Write(buf[:n])
					}
				}
			}
			go forward(a, b)
			go forward(b, a)
		}
	}()
	kill = func() {
		mu.Lock()
		defer mu.Unlock()
		for _, d := range dead {
			d.Store(true)
		}
	}
	conns = func() int {
		mu.Lock()
		defer mu.Unlock()
		return len(dead)
	}
	return "https://" + l.Addr().String(), kill, conns
}

// deadConnClient returns a client from New whose one warm HTTP/2 connection has gone silent.
// setup changes the transport before its first use.
func deadConnClient(t *testing.T, setup ...func(*http.Transport)) (c *Client, conns func() int) {
	t.Helper()
	fake, _ := fakeAPNs(t)
	proxy, kill, conns := silentProxy(t, strings.TrimPrefix(fake.DevURL, "https://"))
	c = New(testKey(t), "KID", "TEAM", "com.example.agentsign")
	c.DevURL = proxy
	tr := c.HTTP.Transport.(*http.Transport)
	tr.TLSClientConfig = &tls.Config{InsecureSkipVerify: true}
	for _, f := range setup {
		f(tr)
	}
	if err := push(c, 5*time.Second); err != nil {
		t.Fatalf("warm-up push: %v", err)
	}
	if n := conns(); n != 1 {
		t.Fatalf("%d connections after the warm-up push", n)
	}
	kill()
	return c, conns
}

// A push on a dead HTTP/2 connection moves to a new one, and later pushes stay there.
func TestSendLeavesADeadHTTP2Connection(t *testing.T) {
	t.Parallel()
	c, conns := deadConnClient(t)
	start := time.Now()
	if err := push(c, 15*time.Second); err != nil {
		t.Fatalf("push on the dead connection: %v", err)
	}
	if d := time.Since(start); d > 8*time.Second {
		t.Errorf("the push took %v", d)
	}
	start = time.Now()
	if err := push(c, 15*time.Second); err != nil {
		t.Fatalf("next push: %v", err)
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Errorf("the next push took %v", d)
	}
	if n := conns(); n != 2 {
		t.Errorf("%d connections, want 2", n)
	}
}

// Parallel pushes that share a dead connection all arrive.
func TestParallelSendsLeaveADeadHTTP2Connection(t *testing.T) {
	t.Parallel()
	c, _ := deadConnClient(t)
	var wg sync.WaitGroup
	for range 5 {
		wg.Go(func() {
			if err := push(c, 15*time.Second); err != nil {
				t.Errorf("push: %v", err)
			}
		})
	}
	wg.Wait()
}

// A push whose own time runs out on a dead connection still frees the next push from it.
func TestShortSendLeavesADeadHTTP2Connection(t *testing.T) {
	t.Parallel()
	c, _ := deadConnClient(t)
	if err := push(c, 200*time.Millisecond); err == nil {
		t.Fatal("a push on the dead connection worked")
	}
	if err := push(c, 2*time.Second); err != nil {
		t.Fatalf("next push: %v", err)
	}
}

// sleepClock is a clock of a machine that slept: the wall time is ahead by d and the monotonic
// reading is not. Only the runtime can make such a time, so this writes the seconds in the
// wall word, which starts at bit 30.
func sleepClock(t *testing.T, d time.Duration) func() time.Time {
	t.Helper()
	now := func() time.Time {
		n := time.Now()
		*(*uint64)(unsafe.Pointer(&n)) += uint64(d/time.Second) << 30
		return n
	}
	before := time.Now()
	after := now()
	if after.Sub(before) > time.Minute || after.Round(0).Sub(before.Round(0)) < d {
		t.Skip("the layout of time.Time changed")
	}
	return now
}

func TestTokenAgeCountsSleep(t *testing.T) {
	c := New(testKey(t), "K", "T", "x")
	a, _ := c.Token()
	c.Now = sleepClock(t, 3*time.Hour)
	if b, _ := c.Token(); a == b {
		t.Fatal("a token from before a 3 hour sleep is still in use")
	}
}

func TestTokenRenewedAfterClockGoesBack(t *testing.T) {
	c := New(testKey(t), "K", "T", "x")
	now := time.Unix(1797465600, 0)
	c.Now = func() time.Time { return now }
	a, _ := c.Token()
	now = now.Add(-2 * time.Hour)
	if b, _ := c.Token(); a == b {
		t.Fatal("a token from the future is still in use")
	}
}

func TestRefusedTokenIsRenewedOnce(t *testing.T) {
	for _, reason := range []string{"ExpiredProviderToken", "InvalidProviderToken"} {
		c, tokens := fakeAPNs(t, answer{status: 403, reason: reason})
		if err := push(c, 5*time.Second); err != nil {
			t.Fatalf("%s: %v", reason, err)
		}
		if got := tokens(); len(got) != 2 || got[0] == got[1] {
			t.Fatalf("%s: %d pushes, same token %v", reason, len(got), len(got) == 2)
		}
	}
}

// distinct counts the different tokens.
func distinct(tokens []string) int {
	m := map[string]bool{}
	for _, s := range tokens {
		m[s] = true
	}
	return len(m)
}

// A key that APNs always refuses does not make a new token for each push.
func TestForcedRenewalsAreLimited(t *testing.T) {
	for _, tc := range []struct {
		reason string
		gap    time.Duration
	}{{"ExpiredProviderToken", expiredRenewGap}, {"InvalidProviderToken", invalidRenewGap}} {
		c, tokens := fakeAPNs(t, repeat(answer{status: 403, reason: tc.reason}, 100)...)
		now := time.Unix(1797465600, 0)
		c.Now = func() time.Time { return now }
		for range 5 {
			if err := push(c, 5*time.Second); err == nil || errors.Is(err, ErrUnregistered) {
				t.Fatalf("%s: err %v", tc.reason, err)
			}
		}
		if n := distinct(tokens()); n != 2 {
			t.Errorf("%s: %d tokens in one moment, want 2", tc.reason, n)
		}
		now = now.Add(tc.gap)
		push(c, 5*time.Second)
		if n := distinct(tokens()); n != 3 {
			t.Errorf("%s: %d tokens after %v, want 3", tc.reason, n, tc.gap)
		}
	}
}

func TestTemporaryErrorsAreRetried(t *testing.T) {
	for _, a := range [][]answer{
		{{status: 500, reason: "InternalServerError"}},
		{{status: 503, reason: "ServiceUnavailable"}, {status: 503, reason: "Shutdown"}},
		{{status: 429, reason: "TooManyRequests"}},
	} {
		t.Run(a[0].reason, func(t *testing.T) {
			t.Parallel()
			c, tokens := fakeAPNs(t, a...)
			if err := push(c, 15*time.Second); err != nil {
				t.Fatal(err)
			}
			if n := len(tokens()); n != len(a)+1 {
				t.Fatalf("%d attempts, want %d", n, len(a)+1)
			}
		})
	}
}

func TestRetriesEnd(t *testing.T) {
	for _, tc := range []struct {
		a    answer
		want int
	}{
		{answer{status: 503, reason: "ServiceUnavailable"}, maxAttempts},
		{answer{status: 429, reason: "TooManyRequests"}, 2},
		{answer{status: 429, reason: "TooManyProviderTokenUpdates"}, 1},
		{answer{status: 400, reason: "BadTopic"}, 1},
		{answer{status: 403, reason: "Forbidden"}, 1},
	} {
		t.Run(tc.a.reason, func(t *testing.T) {
			t.Parallel()
			c, tokens := fakeAPNs(t, repeat(tc.a, 10)...)
			err := push(c, 15*time.Second)
			if err == nil || !strings.Contains(err.Error(), tc.a.reason) || errors.Is(err, ErrUnregistered) {
				t.Fatalf("err %v", err)
			}
			if got := tokens(); len(got) != tc.want || distinct(got) != 1 {
				t.Fatalf("%d attempts with %d tokens, want %d with 1", len(got), distinct(got), tc.want)
			}
		})
	}
}

func TestRetryAfter(t *testing.T) {
	t.Parallel()
	c, _ := fakeAPNs(t, answer{status: 503, reason: "ServiceUnavailable", retryAfter: "2"})
	start := time.Now()
	if err := push(c, 10*time.Second); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d < 2*time.Second {
		t.Errorf("tried again after %v, want 2s", d)
	}
	// A wait that does not fit ends the push at once.
	c, tokens := fakeAPNs(t, answer{status: 503, reason: "ServiceUnavailable", retryAfter: "60"})
	start = time.Now()
	if err := push(c, 10*time.Second); err == nil || len(tokens()) != 1 {
		t.Fatalf("err %v after %d attempts", err, len(tokens()))
	}
	if d := time.Since(start); d > 2*time.Second {
		t.Errorf("gave up after %v", d)
	}
}

func TestErrUnregistered(t *testing.T) {
	for _, a := range []answer{
		{status: 410, reason: "Unregistered"},
		{status: 410, reason: "ExpiredToken"},
		{status: 400, reason: "BadDeviceToken"},
		{status: 400, reason: "DeviceTokenNotForTopic"},
	} {
		c, tokens := fakeAPNs(t, a)
		err := push(c, 5*time.Second)
		if !errors.Is(err, ErrUnregistered) || !strings.Contains(err.Error(), a.reason) || len(tokens()) != 1 {
			t.Errorf("%d %s: err %v after %d attempts", a.status, a.reason, err, len(tokens()))
		}
	}
}

// The log gets the error text, so it must not hold the device token.
func TestNetworkErrorHidesTheDeviceToken(t *testing.T) {
	c := New(testKey(t), "K", "T", "x")
	c.DevURL = "https://127.0.0.1:1"
	err := push(c, 300*time.Millisecond)
	if err == nil || strings.Contains(err.Error(), "deadbeef") {
		t.Fatalf("err %v", err)
	}
}

// A push that never went out is not a success.
func TestSendWithAnEndedContext(t *testing.T) {
	c, tokens := fakeAPNs(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := c.Send(ctx, "development", "deadbeef", Notification{ID: "id"}); !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v", err)
	}
	if len(tokens()) != 0 {
		t.Fatal("a push went out")
	}
}
