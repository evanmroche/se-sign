// Package apns sends SE Sign alerts through Apple Push Notification service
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

// Notification is what one push carries. It holds the request ID only, never
// the data to sign.
type Notification struct {
	ID        string
	RK        string
	RelayName string
	Expires   int64
}

// Client sends pushes. Set the URL fields and HTTP to point it at a test server.
type Client struct {
	KeyID   string
	TeamID  string
	Topic   string
	ProdURL string
	DevURL  string
	HTTP    *http.Client
	Now     func() time.Time

	key *ecdsa.PrivateKey

	mu       sync.Mutex
	token    string
	tokenIat time.Time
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
			Timeout:   15 * time.Second,
			Transport: &http.Transport{ForceAttemptHTTP2: true},
		},
		Now: time.Now,
		key: key,
	}
}

// Token returns the current JWT, and makes a new one every 50 minutes.
func (c *Client) Token() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.Now()
	if c.token != "" && now.Sub(c.tokenIat) < tokenLifetime {
		return c.token, nil
	}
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
	APS aps    `json:"aps"`
	RID string `json:"rid"`
	RK  string `json:"rk"`
	// Exp is when the request expires, so the phone can sweep away a stale banner.
	Exp int64 `json:"exp"`
}

// clearPayload is a background push: the phone removes the banner of request Clear.
type clearPayload struct {
	APS struct {
		ContentAvailable int `json:"content-available"`
	} `json:"aps"`
	Clear string `json:"clear"`
	RK    string `json:"rk"`
}

// ClearBody returns the JSON body of a clear push for n.
func ClearBody(n Notification) ([]byte, error) {
	var p clearPayload
	p.APS.ContentAvailable = 1
	p.Clear, p.RK = n.ID, n.RK
	return json.Marshal(p)
}

// Body returns the JSON body of the push for n.
func Body(n Notification) ([]byte, error) {
	return json.Marshal(payload{
		APS: aps{
			Alert:             alert{Title: "SE Sign", Body: "New request from " + n.RelayName},
			Sound:             "default",
			MutableContent:    1,
			InterruptionLevel: "time-sensitive",
			Category:          "SIGN_REQUEST",
			ThreadID:          "se-sign",
		},
		RID: n.ID,
		RK:  n.RK,
		Exp: n.Expires,
	})
}

// Send pushes n to the device token. env is "production" or "development".
func (c *Client) Send(ctx context.Context, env, deviceToken string, n Notification) error {
	body, err := Body(n)
	if err != nil {
		return err
	}
	return c.post(ctx, env, deviceToken, n, body, "alert", "10", strconv.FormatInt(n.Expires, 10))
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
	return c.post(ctx, env, deviceToken, Notification{ID: n.ID + "-clear", RK: n.RK}, body, "background", "5", exp)
}

func (c *Client) post(ctx context.Context, env, deviceToken string, n Notification, body []byte, pushType, prio, expiration string) error {
	base := c.DevURL
	if env == "production" {
		base = c.ProdURL
	}
	tok, err := c.Token()
	if err != nil {
		return err
	}
	// A kept-alive HTTP/2 connection can die without a word when the network changes (a VPN
	// reconnects, the Mac wakes). A request on it then hangs until its deadline. So each attempt
	// gets 5 seconds, and a network error drops idle connections and tries once more on a new one.
	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		if ctx.Err() != nil {
			break
		}
		actx, cancel := context.WithTimeout(ctx, 5*time.Second)
		retry, err := c.send(actx, base, deviceToken, tok, body, n, pushType, prio, expiration)
		cancel()
		if err == nil || !retry {
			return err
		}
		lastErr = err
		c.HTTP.CloseIdleConnections()
	}
	return lastErr
}

// send makes one attempt. retry is true for a network error, false for an answer from APNs.
func (c *Client) send(ctx context.Context, base, deviceToken, tok string, body []byte, n Notification, pushType, prio, expiration string) (retry bool, err error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/3/device/"+deviceToken, bytes.NewReader(body))
	if err != nil {
		return false, err
	}
	req.Header.Set("authorization", "bearer "+tok)
	req.Header.Set("apns-topic", c.Topic)
	req.Header.Set("apns-push-type", pushType)
	req.Header.Set("apns-priority", prio)
	req.Header.Set("apns-expiration", expiration)
	req.Header.Set("apns-collapse-id", n.ID)
	req.Header.Set("content-type", "application/json")
	resp, err := c.HTTP.Do(req)
	if err != nil {
		return true, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return false, fmt.Errorf("apns: status %d: %s", resp.StatusCode, bytes.TrimSpace(msg))
	}
	return false, nil
}
