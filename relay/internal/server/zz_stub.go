package server

import (
	"context"
	"errors"
	"net"
	"time"
)

// This file holds stubs. Team agent owns the real ones, in agent.go and
// request.go. Remove it at the merge.

func (s *Server) acceptLoop(l net.Listener, _ string, handle func(net.Conn)) error {
	for {
		c, err := l.Accept()
		if errors.Is(err, net.ErrClosed) {
			return err
		}
		if err != nil {
			time.Sleep(5 * time.Millisecond)
			continue
		}
		go handle(c)
	}
}

// Shutdown fails the pending requests, and gives the replies a moment to go out. The
// real one waits for each reply.
func (s *Server) Shutdown(context.Context) {
	s.mu.Lock()
	s.failAllLocked("relay stopped")
	s.mu.Unlock()
	time.Sleep(200 * time.Millisecond)
}

// expireLocked ends every pending request past its expires time. The timer of a
// request stops while the machine sleeps, so this compares wall-clock seconds.
func (s *Server) expireLocked(now time.Time) {
	for _, r := range s.reqs {
		if r.State == StatePending && now.Unix() >= r.Expires {
			s.finishLocked(r, StateExpired, "no answer in time", nil)
		}
	}
}
