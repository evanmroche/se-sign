// Package caller finds out which process is on the other end of a Unix socket.
package caller

import (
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

// maxParents is how many parent processes the chain follows.
const maxParents = 4

func userName(uid uint32) string {
	u, err := user.LookupId(strconv.FormatUint(uint64(uid), 10))
	if err != nil {
		return ""
	}
	return u.Username
}
