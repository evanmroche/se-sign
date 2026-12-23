//go:build darwin

package caller

import (
	"encoding/binary"
	"errors"
	"net"
	"syscall"
	"unsafe"
)

// PeerUID reads only the uid of the peer from the kernel (LOCAL_PEERCRED). It does not
// read passwd or the caller's process, so it is cheap. Use it to check limits before Get.
func PeerUID(c *net.UnixConn) (uint32, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred [sizeofXucred]byte
	var credErr error
	err = raw.Control(func(fd uintptr) {
		n := uint32(len(cred))
		_, _, e := syscall.Syscall6(syscall.SYS_GETSOCKOPT, fd, solLocal, localPeerCred,
			uintptr(unsafe.Pointer(&cred[0])), uintptr(unsafe.Pointer(&n)), 0)
		if e != 0 {
			credErr = e
		} else if n < 8 {
			credErr = errors.New("caller: short xucred")
		}
	})
	if err != nil {
		return 0, err
	}
	if credErr != nil {
		return 0, credErr
	}
	if binary.LittleEndian.Uint32(cred[0:4]) != xucredVersion {
		return 0, errors.New("caller: unknown xucred version")
	}
	return binary.LittleEndian.Uint32(cred[4:8]), nil
}
