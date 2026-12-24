package server

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
)

// scriptPusher gives set results. With hang, Send waits for the end of its context or for free.
type scriptPusher struct {
	sendErr, clearErr error
	hang              bool
	begun, free       chan struct{}
}

func (*scriptPusher) HasKey(string) bool { return true }

func (p *scriptPusher) Send(ctx context.Context, env, token string, n apns.Notification) error {
	p.begun <- struct{}{}
	if p.hang {
		select {
		case <-ctx.Done():
			return errors.New("no answer from the push server")
		case <-p.free:
		}
	}
	return p.sendErr
}

func (p *scriptPusher) Clear(ctx context.Context, env, token string, n apns.Notification) error {
	return p.clearErr
}

// The relay keeps the result of each push of a request, for agent-sign health and the alerts.
func TestPushResultsAreNoted(t *testing.T) {
	const dev = "16 Pro"
	dead := fmt.Errorf("apns: status 410: %w", apns.ErrUnregistered)
	deny := func(h *harness, p *scriptPusher, id string) { h.answer(id, false, "") }
	newToken := func(h *harness) {
		if st, b := h.do("POST", "/v1/token", []byte(`{"apns_token":"beef","apns_env":"development"}`)); st != 200 {
			h.t.Fatalf("token: %d %s", st, b)
		}
	}
	for name, c := range map[string]struct {
		p       scriptPusher
		timeout time.Duration
		act     func(h *harness, p *scriptPusher, id string) // after Send began. nil: let the request expire
		reason  string                                       // a part of the noted failure
		fails   int
		known   bool
		token   bool // the device still has a token
	}{
		"sent":             {act: deny, known: true, token: true},
		"alert failed":     {p: scriptPusher{sendErr: errors.New("apns: status 500")}, act: deny, reason: "status 500", fails: 1, known: true, token: true},
		"alert dead token": {p: scriptPusher{sendErr: dead}, act: deny, reason: "410", fails: 1, known: true},
		"clear dead token": {p: scriptPusher{clearErr: dead}, act: deny, reason: "410", fails: 1, known: true},
		"clear failed":     {p: scriptPusher{clearErr: errors.New("apns: status 500")}, act: deny, known: true, token: true},
		"no answer until the request expired": {p: scriptPusher{hang: true}, timeout: 200 * time.Millisecond,
			reason: errPushExpired.Error(), fails: 1, known: true, token: true},
		"stopped by an answer": {p: scriptPusher{hang: true}, act: deny, token: true},
		"dead token that the device replaced": {p: scriptPusher{hang: true, sendErr: dead}, token: true,
			act: func(h *harness, p *scriptPusher, id string) {
				newToken(h)
				close(p.free)
				// The result of the old token is in the journal before the request ends.
				eventually(t, "the push error", func() bool { return strings.Contains(h.logs.String(), "push id="+id) })
				deny(h, p, id)
			}},
	} {
		t.Run(name, func(t *testing.T) {
			h := newHarness(t, nil)
			if c.timeout != 0 {
				h.s.Timeout = c.timeout
			}
			p := &c.p
			p.begun, p.free = make(chan struct{}, 1), make(chan struct{})
			h.s.Push = p
			h.pair()
			ch := asyncSign(h.client(), h.loginPub, []byte("n"))
			select {
			case <-p.begun:
			case <-time.After(5 * time.Second):
				t.Fatal("no alert push")
			}
			if c.act != nil {
				c.act(h, p, h.waitPending(1)[0].ID)
			}
			waitResult(t, ch)
			// The alert and the clear push are both over when this returns.
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			h.s.Shutdown(ctx)
			if ctx.Err() != nil {
				t.Fatal("the pushes did not end")
			}
			reason, fails, known := h.pushSeen(dev)
			if known != c.known || fails != c.fails || !strings.Contains(reason, c.reason) || (c.reason == "" && reason != "") {
				t.Errorf("noted %q, %d failures, known %v", reason, fails, known)
			}
			if got := h.s.Devices()[0].Push; got != c.token {
				t.Errorf("device has a token: %v, want %v", got, c.token)
			}
		})
	}
}

// notePush notes the result of a push to the token that the device has now.
func (h *harness) notePush(device string, err error) {
	h.t.Helper()
	h.s.mu.Lock()
	var to pushTo
	for _, d := range h.s.devices {
		if d.Device == device {
			to = pushTo{device: d.Device, env: d.APNsEnv, token: d.APNsToken}
		}
	}
	h.s.mu.Unlock()
	if to.device == "" {
		h.t.Fatalf("no device %q", device)
	}
	h.s.notePush(to, err)
}

// pushSeen returns the push state that notePush keeps for a device, or known=false when it
// has none.
func (h *harness) pushSeen(device string) (reason string, fails int, known bool) {
	h.s.mu.Lock()
	defer h.s.mu.Unlock()
	p := h.s.pushes[device]
	if p == nil {
		return "", 0, false
	}
	return p.reason, p.fails, true
}
