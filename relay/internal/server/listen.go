package server

import (
	"net"
	"sync"
)

// Limits on open HTTP connections. A reverse proxy gives every device one
// source address, so the limit per source is generous.
const (
	maxHTTPConns       = 4096
	maxHTTPConnsSource = 256
	// A source that allow_from refuses still gets the signed 403, but only a few
	// connections, so it cannot use up the places of the others.
	maxHTTPConnsRefused = 32
)

// LimitListener closes a new connection when its source, or the relay, has too
// many open ones. Without it, idle connections could use up the file descriptors.
func (s *Server) LimitListener(l net.Listener) net.Listener {
	return &limitListener{Listener: l, s: s, open: map[string]int{}}
}

type limitListener struct {
	net.Listener
	s *Server

	mu      sync.Mutex
	open    map[string]int // open connections per source address
	total   int
	refused int // open connections from sources that allow_from refuses
}

func (l *limitListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		addr := c.RemoteAddr().String()
		host, _, err := net.SplitHostPort(addr)
		if err != nil {
			host = addr
		}
		allowed := l.s.allowed(addr)
		if l.take(host, allowed) {
			return &limitedConn{Conn: c, free: func() { l.free(host, allowed) }}, nil
		}
		c.Close()
		if ok, n := l.s.refusals.allow("too many connections", l.s.Now()); ok {
			l.s.Log.Printf("http refused: too many connections from=%s (%d more since the last line)", addr, n)
		}
	}
}

func (l *limitListener) take(host string, allowed bool) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !allowed {
		if l.refused >= maxHTTPConnsRefused {
			return false
		}
		l.refused++
		return true
	}
	if l.total >= maxHTTPConns || l.open[host] >= maxHTTPConnsSource {
		return false
	}
	l.total++
	l.open[host]++
	return true
}

func (l *limitListener) free(host string, allowed bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if !allowed {
		l.refused--
		return
	}
	l.total--
	if l.open[host]--; l.open[host] <= 0 {
		delete(l.open, host)
	}
}

type limitedConn struct {
	net.Conn
	once sync.Once
	free func()
}

func (c *limitedConn) Close() error {
	c.once.Do(c.free)
	return c.Conn.Close()
}
