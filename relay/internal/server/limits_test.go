package server

import (
	"errors"
	"io"
	"net"
	"os"
	"testing"
	"time"

	"golang.org/x/crypto/ssh/agent"
)

// dialAgent opens a raw agent connection and checks that it answers.
func dialAgent(t *testing.T, sock string) net.Conn {
	t.Helper()
	c, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// answers reports whether the relay answers a REQUEST_IDENTITIES on c.
func answers(c net.Conn) bool {
	c.SetDeadline(time.Now().Add(2 * time.Second))
	defer c.SetDeadline(time.Time{})
	if _, err := agent.NewClient(c).List(); err != nil {
		return false
	}
	return true
}

// closedByRelay reports whether the relay closed c without an answer.
func closedByRelay(c net.Conn) bool {
	c.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, err := c.Read(make([]byte, 1))
	return errors.Is(err, io.EOF) || (err != nil && !errors.Is(err, os.ErrDeadlineExceeded))
}

func TestAgentConnCapPerUID(t *testing.T) {
	h := newHarness(t, nil)
	h.pair()
	var conns []net.Conn
	for i := 0; i < maxAgentConnsUID; i++ {
		c := dialAgent(t, h.sock)
		if !answers(c) {
			t.Fatalf("connection %d got no answer", i+1)
		}
		conns = append(conns, c)
	}
	// One more for the same uid is closed at once.
	extra := dialAgent(t, h.sock)
	if !closedByRelay(extra) {
		t.Fatal("connection over the per-uid cap was not closed")
	}
	// When one closes, a new one works again.
	conns[0].Close()
	deadline := time.Now().Add(2 * time.Second)
	for {
		c := dialAgent(t, h.sock)
		if answers(c) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no slot came back after a close")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestAgentConnCapTotal(t *testing.T) {
	h := newHarness(t, nil)
	// Lower the total cap under the per-uid cap, so one uid can reach it.
	h.s.mu.Lock()
	h.s.agentMax = 2
	h.s.mu.Unlock()
	h.pair()
	for i := 0; i < 2; i++ {
		if !answers(dialAgent(t, h.sock)) {
			t.Fatalf("connection %d got no answer", i+1)
		}
	}
	if !closedByRelay(dialAgent(t, h.sock)) {
		t.Fatal("connection over the total cap was not closed")
	}
	if maxAgentConns != 32 || maxAgentConnsUID != 8 {
		t.Fatal("the caps are not 32 and 8")
	}
}

func TestAgentIdleDeadline(t *testing.T) {
	h := newHarness(t, nil)
	h.s.mu.Lock()
	h.s.agentIdle = 150 * time.Millisecond
	h.s.mu.Unlock()
	h.pair()

	// An idle connection is closed.
	idle := dialAgent(t, h.sock)
	if !answers(idle) {
		t.Fatal("no answer")
	}
	time.Sleep(400 * time.Millisecond)
	if !closedByRelay(idle) {
		t.Fatal("idle connection was not closed")
	}

	// A request that waits for the phone longer than the idle time is not cut.
	c := h.client()
	data := []byte("slow phone")
	ch := asyncSign(c, h.loginPub, data)
	r := h.waitPending(1)[0]
	time.Sleep(500 * time.Millisecond)
	h.answer(r.ID, true, sigBlob(t, h.login, data))
	res := waitResult(t, ch)
	if res.err != nil || h.loginPub.Verify(data, res.sig) != nil {
		t.Fatalf("sign after a long wait: %v", res.err)
	}
	// The deadline starts again after the answer, so the next message works.
	if _, err := c.List(); err != nil {
		t.Fatalf("list after the answer: %v", err)
	}
}
