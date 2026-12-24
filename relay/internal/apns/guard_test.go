package apns

import (
	"context"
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
)

// warmAPNs is fakeAPNs with an open connection, from one push that worked. On a busy machine the
// TLS handshake can take longer than the short times of a test.
func warmAPNs(t *testing.T, answers ...answer) (c *Client, tokens func() []string) {
	t.Helper()
	c, tokens = fakeAPNs(t, append([]answer{{}}, answers...)...)
	if err := push(c, 15*time.Second); err != nil {
		t.Fatalf("warm-up push: %v", err)
	}
	return c, tokens
}

// A cancel during the wait between two attempts is not a push failure.
func TestCancelBetweenAttempts(t *testing.T) {
	c, tokens := warmAPNs(t, repeat(answer{status: 503, reason: "ServiceUnavailable"}, 10)...)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	time.AfterFunc(backoff[0]/2, cancel)
	err := c.Send(ctx, "development", "deadbeef", Notification{ID: "id"})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err %v, want context.Canceled", err)
	}
	if n := len(tokens()) - 1; n != 1 { // less the warm-up push
		t.Fatalf("%d attempts, want 1", n)
	}
}

// cancelAfter ends the context as soon as an answer is in.
type cancelAfter struct {
	http.RoundTripper
	cancel func()
}

func (c cancelAfter) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := c.RoundTripper.RoundTrip(r)
	c.cancel()
	return resp, err
}

// A dead device token is reported as such, also when the caller gives up at the same moment.
func TestCancelDoesNotHideADeadToken(t *testing.T) {
	c := New(testKey(t), "KID", "TEAM", "com.example.agentsign")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c.HTTP = &http.Client{Transport: cancelAfter{gone{}, cancel}}
	err := c.Send(ctx, "development", "deadbeef", Notification{ID: "id"})
	if !errors.Is(err, ErrUnregistered) || errors.Is(err, context.Canceled) {
		t.Fatalf("err %v", err)
	}
}

// gone answers every push with 410.
type gone struct{}

func (gone) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: http.StatusGone, Header: http.Header{},
		Body: io.NopCloser(strings.NewReader(`{"reason":"Unregistered"}`))}, nil
}

// A push that runs out of time is a push failure, and its error keeps the answer of APNs.
func TestDeadlineBetweenAttemptsIsNotACancel(t *testing.T) {
	c, _ := warmAPNs(t, repeat(answer{status: 503, reason: "ServiceUnavailable"}, 10)...)
	err := push(c, backoff[0]/2)
	if err == nil || errors.Is(err, context.Canceled) || !strings.Contains(err.Error(), "ServiceUnavailable") {
		t.Fatalf("err %v", err)
	}
}

// Parallel pushes whose shared token is refused all go out again with one new token.
func TestParallelRefusalsShareOneNewToken(t *testing.T) {
	const pushes = 4
	var mu sync.Mutex
	var got []string
	all := make(chan struct{}) // closed when every push has arrived with the first token
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tok := r.Header.Get("authorization")
		mu.Lock()
		got = append(got, tok)
		first := tok == got[0]
		if len(got) == pushes {
			close(all)
		}
		mu.Unlock()
		if !first {
			return
		}
		select {
		case <-all:
		case <-r.Context().Done():
			return
		}
		w.WriteHeader(http.StatusForbidden)
		io.WriteString(w, `{"reason":"ExpiredProviderToken"}`)
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()
	c := New(testKey(t), "KID", "TEAM", "com.example.agentsign")
	c.DevURL = srv.URL
	c.HTTP = srv.Client()

	var wg sync.WaitGroup
	for range pushes {
		wg.Go(func() {
			if err := push(c, 10*time.Second); err != nil {
				t.Errorf("push: %v", err)
			}
		})
	}
	wg.Wait()
	if len(got) != 2*pushes || distinct(got) != 2 {
		t.Errorf("%d attempts with %d tokens, want %d with 2", len(got), distinct(got), 2*pushes)
	}
}

// closeCounter counts the first Close of a connection.
type closeCounter struct {
	net.Conn
	once   sync.Once
	closed *atomic.Int32
}

func (c *closeCounter) Close() error {
	c.once.Do(func() { c.closed.Add(1) })
	return c.Conn.Close()
}

// After 503 Shutdown the next attempt uses a new connection, and the old one is closed later.
func TestShutdownMovesToANewConnection(t *testing.T) {
	t.Parallel()
	c, _ := fakeAPNs(t, answer{status: 503, reason: "Shutdown"})
	var dials, closed atomic.Int32
	c.HTTP.Transport.(*http.Transport).DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		conn, err := (&net.Dialer{}).DialContext(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		dials.Add(1)
		return &closeCounter{Conn: conn, closed: &closed}, nil
	}
	if err := push(c, 5*time.Second); err != nil {
		t.Fatal(err)
	}
	if n := dials.Load(); n != 2 {
		t.Fatalf("%d connections, want 2", n)
	}
	if n := closed.Load(); n != 0 {
		t.Errorf("%d connections closed at once, but other pushes can still use them", n)
	}
	for end := time.Now().Add(2*attemptTimeout + 5*time.Second); closed.Load() == 0; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal("the old connection is still open")
		}
	}
	if n := closed.Load(); n != 1 {
		t.Errorf("%d connections closed, want only the old one", n)
	}
}

// Only the first of several pushes that fail on one connection replaces the client.
func TestDropConnectionsKeepsANewerClient(t *testing.T) {
	c := New(testKey(t), "K", "T", "x")
	old := c.client()
	c.dropConnections(old)
	fresh := c.client()
	if fresh == old || fresh.Transport == old.Transport {
		t.Fatal("the client was not replaced")
	}
	c.dropConnections(old)
	if c.client() != fresh {
		t.Fatal("a late failure on the old connection replaced the new client")
	}
}

// Pings find a connection that dies while idle, so the next push does not wait on it.
func TestPingsFindADeadIdleConnection(t *testing.T) {
	t.Parallel()
	const faster = 20 // shorten the times of New
	var wait time.Duration
	c, conns := deadConnClient(t, func(tr *http.Transport) {
		if tr.HTTP2 == nil || tr.HTTP2.SendPingTimeout <= 0 || tr.HTTP2.PingTimeout <= 0 {
			t.Fatal("New sets no HTTP/2 pings")
		}
		tr.HTTP2.SendPingTimeout /= faster
		tr.HTTP2.PingTimeout /= faster
		wait = tr.HTTP2.SendPingTimeout + tr.HTTP2.PingTimeout
	})
	time.Sleep(wait + time.Second)
	start := time.Now()
	if err := push(c, 15*time.Second); err != nil {
		t.Fatal(err)
	}
	if d := time.Since(start); d > attemptTimeout/2 {
		t.Errorf("the push took %v", d)
	}
	if n := conns(); n != 2 {
		t.Errorf("%d connections, want 2", n)
	}
}
