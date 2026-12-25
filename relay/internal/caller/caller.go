// Package caller finds out which process is on the other end of a Unix socket.
package caller

import (
	"net"
	"os/user"
	"strconv"
)

// Info describes the process that called the relay. The phone shows it as the
// VM's claim, so it is only as true as the VM.
type Info struct {
	UID     uint32   `json:"uid"`
	User    string   `json:"user"`
	PID     int32    `json:"pid"`
	Exe     string   `json:"exe"`
	Cmdline string   `json:"cmdline"`
	Cwd     string   `json:"cwd"`
	Chain   []string `json:"chain"`
}

// maxCmdline caps the command line we keep.
const maxCmdline = 4096

// maxParents is how many parent processes the chain follows. An agent often stands above a few
// shells and git, and the card names the agent.
const maxParents = 8

// PeerUID reads only the uid of the peer from the kernel. It does not look at passwd or the
// caller's process, so it is cheap and cannot block. Use it to check limits before Get. On a
// system without peer credentials it returns 0.
func PeerUID(c *net.UnixConn) (uint32, error) {
	uid, _, err := peerCred(c)
	return uid, err
}

func userName(uid uint32) string {
	u, err := user.LookupId(strconv.FormatUint(uint64(uid), 10))
	if err != nil {
		return ""
	}
	return u.Username
}
