package server

import (
	"net/http"
	"sync"
	"time"
)

// refusalLimiter writes at most one line a minute for each reason. Any host
// that reaches the port can cause a refusal, so it must not fill the journal.
type refusalLimiter struct {
	mu      sync.Mutex
	last    map[string]time.Time
	dropped map[string]int
}

const refusalEvery = time.Minute

// allow reports whether to write a line for reason now, and how many lines it
// dropped since the last one. The reasons are a fixed set.
func (l *refusalLimiter) allow(reason string, now time.Time) (bool, int) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.last == nil {
		l.last, l.dropped = map[string]time.Time{}, map[string]int{}
	}
	if t, ok := l.last[reason]; ok && now.Sub(t) < refusalEvery && !now.Before(t) {
		l.dropped[reason]++
		return false, 0
	}
	n := l.dropped[reason]
	l.last[reason] = now
	delete(l.dropped, reason)
	return true, n
}

// logRefusal writes the journal line for a refused phone call. It never holds
// a code, a nonce, a signature, or a body.
func (s *Server) logRefusal(r *http.Request, reason string) {
	if ok, dropped := s.refusals.allow(reason, s.Now()); ok {
		s.Log.Printf("http refused: %s from=%s method=%q path=%q (%d more since the last line)",
			reason, r.RemoteAddr, clip(r.Method, 20), clip(r.URL.Path, 100), dropped)
	}
}

// clip shortens text that a caller chose, for a log line.
func clip(s string, n int) string {
	if len(s) > n {
		return s[:n] + "..."
	}
	return s
}
