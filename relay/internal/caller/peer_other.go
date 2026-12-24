//go:build !linux && !darwin

package caller

import "net"

// PeerUID returns 0, as Get does on a system without peer credentials.
func PeerUID(c *net.UnixConn) (uint32, error) { return 0, nil }
