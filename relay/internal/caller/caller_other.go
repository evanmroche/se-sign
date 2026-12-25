//go:build !linux && !darwin

package caller

import "net"

// Supported reports whether this platform gives real peer credentials.
const Supported = false

// Get returns an empty Info. Only Linux and macOS read peer credentials. Other systems
// are for development and tests.
func Get(c *net.UnixConn) (Info, error) {
	return Info{Chain: []string{}}, nil
}

func peerCred(c *net.UnixConn) (uid uint32, pid int, err error) { return 0, 0, nil }
