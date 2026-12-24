//go:build linux

package caller

import (
	"bytes"
	"errors"
	"net"
	"os"
	"strconv"
	"strings"
	"syscall"
)

// Supported reports whether this platform gives real peer credentials.
const Supported = true

// peerCred reads the uid and the pid of the peer from the kernel (SO_PEERCRED).
func peerCred(c *net.UnixConn) (uid uint32, pid int, err error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return 0, 0, err
	}
	var cred *syscall.Ucred
	var credErr error
	err = raw.Control(func(fd uintptr) {
		cred, credErr = syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	})
	if err != nil {
		return 0, 0, err
	}
	if credErr != nil {
		return 0, 0, credErr
	}
	if cred == nil || cred.Pid <= 0 {
		return 0, 0, errors.New("caller: no peer credentials")
	}
	return cred.Uid, int(cred.Pid), nil
}

// Get reads SO_PEERCRED from the socket, then the caller's /proc entries.
// The uid comes from the kernel. Everything else is best effort, because the
// process can exit or change between the read and the use. exe and cwd need
// ptrace access to the caller, so they stay empty when the relay may not read them.
func Get(c *net.UnixConn) (Info, error) {
	uid, pid, err := peerCred(c)
	if err != nil {
		return Info{}, err
	}
	info := Info{UID: uid, PID: int32(pid), User: userName(uid)}
	dir := "/proc/" + strconv.Itoa(pid)
	info.Exe, _ = os.Readlink(dir + "/exe")
	info.Cwd, _ = os.Readlink(dir + "/cwd")
	if b, err := os.ReadFile(dir + "/cmdline"); err == nil {
		if len(b) > maxCmdline {
			b = b[:maxCmdline]
		}
		b = bytes.TrimRight(b, "\x00")
		info.Cmdline = string(bytes.ReplaceAll(b, []byte{0}, []byte{' '}))
	}
	info.Chain = chain(pid)
	return info, nil
}

// chain returns the comm names of pid and up to maxParents parents.
func chain(pid int) []string {
	out := []string{}
	for i := 0; i <= maxParents && pid > 0; i++ {
		dir := "/proc/" + strconv.Itoa(pid)
		comm, err := os.ReadFile(dir + "/comm")
		if err != nil {
			break
		}
		out = append(out, strings.TrimRight(string(comm), "\n"))
		pid = parentPID(dir + "/stat")
	}
	return out
}

// parentPID reads the ppid field from /proc/<pid>/stat. The comm field can
// hold spaces and parentheses, so parse after the last ')'.
func parentPID(path string) int {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	i := bytes.LastIndexByte(b, ')')
	if i < 0 {
		return 0
	}
	f := strings.Fields(string(b[i+1:]))
	if len(f) < 2 {
		return 0
	}
	ppid, err := strconv.Atoi(f[1])
	if err != nil {
		return 0
	}
	return ppid
}
