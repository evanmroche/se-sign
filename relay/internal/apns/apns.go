// Package apns sends Agent Sign alerts through Apple Push Notification service
// with token (JWT) authentication.
package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"sync"
	"time"
)

// Apple's endpoints.
const (
	ProductionURL  = "https://api.push.apple.com"
	DevelopmentURL = "https://api.sandbox.push.apple.com"
)

// tokenLifetime is how long one JWT is used. Apple refuses tokens older than
// an hour.
const tokenLifetime = 50 * time.Minute

const (
	// maxAttempts is how often one push is tried.
	maxAttempts = 3
	// attemptTimeout ends an attempt on a connection that gives no answer.
	attemptTimeout = 5 * time.Second
	// expiredRenewGap and invalidRenewGap are the shortest times between two JWTs that a
	// refusal forces. Apple limits how often a provider may change its token. An invalid
	// token usually means a wrong key or team, which a new token does not fix.
	expiredRenewGap = time.Minute
	invalidRenewGap = 20 * time.Minute
)

// backoff is the wait before the second and the third attempt.
var backoff = [maxAttempts - 1]time.Duration{500 * time.Millisecond, 2 * time.Second}

// ErrUnregistered means that APNs no longer takes this device token for this app and
// environment. More pushes to the token are useless. Test for it with errors.Is.
var ErrUnregistered = errors.New("apns: the device token is not registered")

// statusError is an answer from APNs that is not 200.
type statusError struct {
	status     int
	reason     string
	retryAfter time.Duration
}

func (e *statusError) Error() string {
	return fmt.Sprintf("apns: status %d: %s", e.status, e.reason)
}

// Is makes errors.Is(err, ErrUnregistered) true for the answers that mean a dead token.
func (e *statusError) Is(target error) bool {
	return target == ErrUnregistered && (e.status == http.StatusGone ||
		e.status == http.StatusBadRequest && (e.reason == "BadDeviceToken" || e.reason == "DeviceTokenNotForTopic"))
}

// Notification is what one push carries, never the data to sign. With a Blob, Apple sees only the
// Blob and a fixed text. Without one, the push names the request and the relay: the phone's app is
// from before the sealed push.
type Notification struct {
	ID        string
	RK        string
	RelayName string
	Expires   int64
	Blob      []byte
}

// collapseID makes one banner of all tries of a push.
func (n Notification) collapseID() string {
	if n.Blob == nil {
		return n.ID
	}
	sum := sha256.Sum256(n.Blob)
	return base64.RawURLEncoding.EncodeToString(sum[:])[:32]
}

// Client sends pushes. Set the URL fields and HTTP to point it at a test server.
type Client struct {
	KeyID   string
	TeamID  string
	Topic   string
	ProdURL string
	DevURL  string
	// HTTP is replaced by a copy with a new transport after a network error. Set it only
	// before the first push.
	HTTP *http.Client
	Now  func() time.Time

	key *ecdsa.PrivateKey

	mu       sync.Mutex
	token    string
	tokenIat time.Time
	// forcedAt is when a refusal last forced a new token.
	forcedAt time.Time
}

// LoadKey reads a PKCS#8 .p8 file that holds a P-256 private key.
func LoadKey(path string) (*ecdsa.PrivateKey, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseKey(b)
}

// ParseKey parses PEM PKCS#8 bytes that hold a P-256 private key.
func ParseKey(b []byte) (*ecdsa.PrivateKey, error) {
	blk, _ := pem.Decode(b)
	if blk == nil {
		return nil, errors.New("apns: key file is not PEM")
	}
	k, err := x509.ParsePKCS8PrivateKey(blk.Bytes)
	if err != nil {
		return nil, err
	}
	ek, ok := k.(*ecdsa.PrivateKey)
	if !ok || ek.Curve != elliptic.P256() {
		return nil, errors.New("apns: key is not a P-256 key")
	}
	return ek, nil
}

// New returns a Client for the given key.
func New(key *ecdsa.PrivateKey, keyID, teamID, topic string) *Client {
	return &Client{
		KeyID:   keyID,
		TeamID:  teamID,
		Topic:   topic,
		ProdURL: ProductionURL,
		DevURL:  DevelopmentURL,
		HTTP: &http.Client{
			Timeout: 15 * time.Second,
			Transport: &http.Transport{
				ForceAttemptHTTP2:   true,
				TLSHandshakeTimeout: 10 * time.Second,
				IdleConnTimeout:     90 * time.Second,
				// A ping finds a connection that died while it was idle.
				HTTP2: &http.HTTP2Config{SendPingTimeout: 15 * time.Second, PingTimeout: 5 * time.Second},
			},
		},
		Now: time.Now,
		key: key,
	}
}

// Token returns the current JWT, and makes a new one every 50 minutes.
func (c *Client) Token() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.wallNow()
	if c.token != "" && within(now, c.tokenIat, tokenLifetime) {
		return c.token, nil
	}
	return c.newTokenLocked(now)
}

// renewToken replaces the token that APNs refused and reports whether there is another one
// to try. It makes no new token when the last forced one is less than gap ago.
func (c *Client) renewToken(refused string, gap time.Duration) (bool, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.token != refused {
		return true, nil // another push renewed it
	}
	now := c.wallNow()
	if !c.forcedAt.IsZero() && within(now, c.forcedAt, gap) {
		return false, nil
	}
	if _, err := c.newTokenLocked(now); err != nil {
		return false, err
	}
	c.forcedAt = now
	return true, nil
}

// wallNow is the wall-clock time. Go's monotonic clock stops while the machine sleeps, so an
// age measured with it can be hours too small.
func (c *Client) wallNow() time.Time { return c.Now().Round(0) }

// within reports whether now is less than d after start. A start in the future means that the
// clock was set back, and does not count.
func within(now, start time.Time, d time.Duration) bool {
	age := now.Sub(start)
	return age >= 0 && age < d
}

func (c *Client) newTokenLocked(now time.Time) (string, error) {
	t, err := MakeJWT(c.key, c.KeyID, c.TeamID, now)
	if err != nil {
		return "", err
	}
	c.token, c.tokenIat = t, now
	return t, nil
}

// MakeJWT makes an ES256 JWT. The signature is raw r||s, 64 bytes, as JWS
// requires, not DER.
func MakeJWT(key *ecdsa.PrivateKey, keyID, teamID string, now time.Time) (string, error) {
	enc := base64.RawURLEncoding
	h, err := json.Marshal(map[string]string{"alg": "ES256", "kid": keyID})
	if err != nil {
		return "", err
	}
	cl, err := json.Marshal(map[string]any{"iss": teamID, "iat": now.Unix()})
	if err != nil {
		return "", err
	}
	signing := enc.EncodeToString(h) + "." + enc.EncodeToString(cl)
	sum := sha256.Sum256([]byte(signing))
	r, s, err := ecdsa.Sign(rand.Reader, key, sum[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return signing + "." + enc.EncodeToString(sig), nil
}

type alert struct {
	Title string `json:"title"`
	Body  string `json:"body"`
}

type aps struct {
	Alert             alert  `json:"alert"`
	Sound             string `json:"sound"`
	MutableContent    int    `json:"mutable-content"`
	InterruptionLevel string `json:"interruption-level"`
	Category          string `json:"category"`
	ThreadID          string `json:"thread-id"`
}

type payload struct {
	APS  aps    `json:"aps"`
	Blob []byte `json:"b,omitempty"`
	// The fields of a push with no Blob.
	RID string `json:"rid,omitempty"`
	RK  string `json:"rk,omitempty"`
	// Exp is when the request expires, so the phone can sweep away a stale banner.
	Exp int64 `json:"exp,omitempty"`
}

// clearPayload is a background push: the phone removes the banner of the request in Blob, or else
// of request Clear.
type clearPayload struct {
	APS struct {
		ContentAvailable int `json:"content-available"`
	} `json:"aps"`
	Blob  []byte `json:"b,omitempty"`
	Clear string `json:"clear,omitempty"`
	RK    string `json:"rk,omitempty"`
}

// ClearBody returns the JSON body of a clear push for n.
func ClearBody(n Notification) ([]byte, error) {
	var p clearPayload
	p.APS.ContentAvailable = 1
	if n.Blob != nil {
		p.Blob = n.Blob
	} else {
		p.Clear, p.RK = n.ID, n.RK
	}
	return json.Marshal(p)
}

// Body returns the JSON body of the push for n.
func Body(n Notification) ([]byte, error) {
	p := payload{APS: aps{
		Alert:             alert{Title: "Agent Sign", Body: "A request is waiting. Open Agent Sign."},
		Sound:             "default",
		MutableContent:    1,
		InterruptionLevel: "time-sensitive",
		Category:          "SIGN_REQUEST",
		ThreadID:          "agent-sign",
	}}
	if n.Blob != nil {
		p.Blob = n.Blob
	} else {
		p.APS.Alert.Body = "New request from " + n.RelayName
		p.RID, p.RK, p.Exp = n.ID, n.RK, n.Expires
	}
	return json.Marshal(p)
}

// Send pushes n to the device token. env is "production" or "development".
func (c *Client) Send(ctx context.Context, env, deviceToken string, n Notification) error {
	body, err := Body(n)
	if err != nil {
		return err
	}
	return c.post(ctx, env, deviceToken, n.collapseID(), body, "alert", "10", strconv.FormatInt(n.Expires, 10))
}

// Clear sends a background push that tells the phone to remove the banner of request n. It
// is best effort: iOS may delay or drop background pushes.
func (c *Client) Clear(ctx context.Context, env, deviceToken string, n Notification) error {
	body, err := ClearBody(n)
	if err != nil {
		return err
	}
	// Keep it for 10 minutes: a phone that is off still clears the banner when it comes back.
	exp := strconv.FormatInt(c.Now().Add(10*time.Minute).Unix(), 10)
	collapse := n.collapseID()
	if n.Blob == nil {
		collapse += "-clear" // a sealed clear push has a Blob of its own
	}
	return c.post(ctx, env, deviceToken, collapse, body, "background", "5", exp)
}

// post sends one push. It tries again, in the time that ctx leaves, after a network error, a
// temporary error at APNs, and a refused JWT.
func (c *Client) post(ctx context.Context, env, deviceToken, collapse string, body []byte, pushType, prio, expiration string) error {
	base := c.DevURL
	if env == "production" {
		base = c.ProdURL
	}
	newRequest := func(tok string) (*http.Request, error) {
		req, err := http.NewRequest(http.MethodPost, base+"/3/device/"+deviceToken, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.Header.Set("authorization", "bearer "+tok)
		req.Header.Set("apns-topic", c.Topic)
		req.Header.Set("apns-push-type", pushType)
		req.Header.Set("apns-priority", prio)
		req.Header.Set("apns-expiration", expiration)
		req.Header.Set("apns-collapse-id", collapse)
		req.Header.Set("content-type", "application/json")
		return req, nil
	}
	renewed, throttled := false, false
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("apns: not sent: %w", err)
		}
		tok, err := c.Token()
		if err != nil {
			return err
		}
		req, err := newRequest(tok)
		if err != nil {
			return err
		}
		hc := c.client()
		err = send(ctx, hc, req)
		if err == nil {
			return nil
		}
		if ctx.Err() == context.Canceled {
			return canceled(ctx, err) // this says nothing about the connection
		}

		var wait time.Duration
		if attempt < len(backoff) {
			wait = backoff[attempt]
		}
		var se *statusError
		switch {
		case !errors.As(err, &se):
			// A kept-alive HTTP/2 connection can die without a word when the network changes (a
			// VPN reconnects, the Mac wakes). A request on it then hangs until its deadline. So
			// the next attempt, and the next push, get a new connection.
			c.dropConnections(hc)
			if errors.Is(err, context.DeadlineExceeded) {
				wait = 0 // the attempt waited long enough
			}
		case se.status == http.StatusForbidden && (se.reason == "ExpiredProviderToken" || se.reason == "InvalidProviderToken"):
			if renewed {
				return err
			}
			renewed = true
			gap := expiredRenewGap
			if se.reason == "InvalidProviderToken" {
				gap = invalidRenewGap
			}
			if ok, terr := c.renewToken(tok, gap); terr != nil || !ok {
				return errors.Join(err, terr)
			}
			wait = 0
		case se.status == http.StatusTooManyRequests && se.reason == "TooManyRequests" && !throttled:
			// Too many pushes to this device: one more try, after the longer wait.
			throttled = true
			wait = max(backoff[len(backoff)-1], se.retryAfter)
		case se.status >= 500:
			if se.reason == "Shutdown" {
				c.dropConnections(hc)
			}
			wait = max(wait, se.retryAfter)
		default:
			return err
		}
		if attempt+1 >= maxAttempts || !sleep(ctx, wait) {
			return canceled(ctx, err)
		}
	}
}

// canceled returns err, the result of the last attempt. When the caller gave up, the error also
// matches context.Canceled, so that it does not count as a push failure. ErrUnregistered stays as
// it is: a dead device token is dead, whoever still waits.
func canceled(ctx context.Context, err error) error {
	if ctx.Err() == context.Canceled && !errors.Is(err, context.Canceled) && !errors.Is(err, ErrUnregistered) {
		return fmt.Errorf("%w (%w)", err, context.Canceled)
	}
	return err
}

// sleep waits d. It returns false, at once if it can, when ctx ends first.
func sleep(ctx context.Context, d time.Duration) bool {
	if end, ok := ctx.Deadline(); ok && time.Until(end) <= d {
		return false
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func (c *Client) client() *http.Client {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.HTTP
}

// dropConnections makes later attempts use new connections, if failed is still the current
// client. CloseIdleConnections alone does not do it: a stream that just timed out still counts
// as open for a moment, and its connection then stays in the pool.
func (c *Client) dropConnections(failed *http.Client) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.HTTP != failed {
		return // another push did it
	}
	tr, ok := failed.Transport.(*http.Transport)
	if !ok {
		failed.CloseIdleConnections()
		return
	}
	fresh := *failed
	fresh.Transport = tr.Clone()
	c.HTTP = &fresh
	// Other pushes can still use the old connections. Each attempt ends by then.
	time.AfterFunc(2*attemptTimeout, tr.CloseIdleConnections)
}

// send makes one attempt. Every answer from APNs that is not 200 is a *statusError. Any other
// error is a network error.
func send(ctx context.Context, hc *http.Client, req *http.Request) error {
	ctx, cancel := context.WithTimeout(ctx, attemptTimeout)
	defer cancel()
	resp, err := hc.Do(req.WithContext(ctx))
	if err != nil {
		// The text of a url.Error holds the URL, and so the device token. Keep it out of the log.
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return fmt.Errorf("apns: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		return nil
	}
	msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
	var answer struct {
		Reason string `json:"reason"`
	}
	if json.Unmarshal(msg, &answer) != nil || answer.Reason == "" {
		answer.Reason = strconv.Quote(string(bytes.TrimSpace(msg)))
	}
	se := &statusError{status: resp.StatusCode, reason: answer.Reason}
	if n, err := strconv.Atoi(resp.Header.Get("Retry-After")); err == nil && n > 0 {
		se.retryAfter = time.Duration(min(n, 3600)) * time.Second
	}
	return se
}
