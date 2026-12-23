//go:build linux

package caller

import (
	"errors"
	"net"
	"syscall"
)

// PeerUID reads only the uid of the peer from the kernel. It does not read passwd or
// /proc, so it is cheap and cannot block. Use it to check limits before Get.
func PeerUID(c *net.UnixConn) (uint32, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *syscall.Ucred
	var credErr error
	err = raw.Control(func(fd uintptr) {
		cred, credErr = syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	})
	if err != nil {
		return 0, err
	}
	if credErr != nil {
		return 0, credErr
	}
	if cred == nil || cred.Pid <= 0 {
		return 0, errors.New("caller: no peer credentials")
	}
	return cred.Uid, nil
}
