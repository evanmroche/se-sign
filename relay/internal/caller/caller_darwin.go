//go:build darwin

package caller

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"syscall"
	"unsafe"
)

// Supported reports whether this platform gives real peer credentials.
const Supported = true

// macOS constants. They are stable kernel ABI. The syscall package does not
// export them, and golang.org/x/sys is not a dependency of the relay.
const (
	solLocal        = 0 // SOL_LOCAL
	localPeerCred   = 1 // LOCAL_PEERCRED, struct xucred
	localPeerPID    = 2 // LOCAL_PEERPID, pid_t
	xucredVersion   = 0 // XUCRED_VERSION
	sizeofXucred    = 76
	ctlKern         = 1  // CTL_KERN
	kernProc        = 14 // KERN_PROC
	kernProcPID     = 1  // KERN_PROC_PID
	kernProcArgs2   = 49 // KERN_PROCARGS2
	sizeofKinfoProc = 648
	offComm         = 243 // kinfo_proc.kp_proc.p_comm
	lenComm         = 17  // MAXCOMLEN + 1
	offPpid         = 560 // kinfo_proc.kp_eproc.e_ppid
	procInfoPIDInfo = 2   // PROC_INFO_CALL_PIDINFO
	pidVnodePath    = 9   // PROC_PIDVNODEPATHINFO
	sizeofVnodePath = 2352
	offCdirPath     = 152 // proc_vnodepathinfo.pvi_cdir.vip_path
	maxPath         = 1024
	maxArgs         = 256 << 10
)

// Get reads LOCAL_PEERCRED and LOCAL_PEERPID from the socket, then the
// caller's process with sysctl and proc_info. The uid comes from the kernel.
// Everything else is best effort, because the process can exit or change
// between the read and the use. The kernel gives exe, cmdline, and cwd only
// for a process of the same uid (or to root), so for another user's process
// those fields stay empty. Nothing here blocks.
func Get(c *net.UnixConn) (Info, error) {
	raw, err := c.SyscallConn()
	if err != nil {
		return Info{}, err
	}
	var cred [sizeofXucred]byte
	var pid int
	var credErr, pidErr error
	err = raw.Control(func(fd uintptr) {
		n := uint32(len(cred))
		_, _, e := syscall.Syscall6(syscall.SYS_GETSOCKOPT, fd, solLocal, localPeerCred,
			uintptr(unsafe.Pointer(&cred[0])), uintptr(unsafe.Pointer(&n)), 0)
		if e != 0 {
			credErr = e
		} else if n < 8 {
			credErr = errors.New("caller: short xucred")
		}
		pid, pidErr = syscall.GetsockoptInt(int(fd), solLocal, localPeerPID)
	})
	if err != nil {
		return Info{}, err
	}
	if credErr != nil {
		return Info{}, credErr
	}
	if binary.LittleEndian.Uint32(cred[0:4]) != xucredVersion {
		return Info{}, errors.New("caller: unknown xucred version")
	}
	if pidErr != nil || pid <= 0 {
		return Info{}, errors.New("caller: no peer pid")
	}
	uid := binary.LittleEndian.Uint32(cred[4:8])
	info := Info{UID: uid, PID: int32(pid), User: userName(uid)}
	info.Exe, info.Cmdline = procArgs(pid)
	info.Cwd = procCwd(pid)
	info.Chain = chain(pid)
	return info, nil
}

// sysctl calls __sysctl with a numeric MIB and fills buf. It returns the
// number of bytes the kernel wrote.
func sysctl(mib []int32, buf []byte) (int, error) {
	n := uintptr(len(buf))
	_, _, e := syscall.Syscall6(syscall.SYS___SYSCTL,
		uintptr(unsafe.Pointer(&mib[0])), uintptr(len(mib)),
		uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)), 0, 0)
	if e != 0 {
		return 0, e
	}
	return int(n), nil
}

// procArgs reads kern.procargs2: int32 argc, the exec path, NUL padding, then
// argc NUL-terminated arguments, then the environment (not read).
func procArgs(pid int) (exe, cmdline string) {
	buf := make([]byte, maxArgs)
	n, err := sysctl([]int32{ctlKern, kernProcArgs2, int32(pid)}, buf)
	if err != nil || n < 4 {
		return "", ""
	}
	return parseProcArgs(buf[:n])
}

func parseProcArgs(b []byte) (exe, cmdline string) {
	if len(b) < 4 {
		return "", ""
	}
	argc := int(binary.LittleEndian.Uint32(b[0:4]))
	b = b[4:]
	i := bytes.IndexByte(b, 0)
	if i < 0 {
		return string(b), ""
	}
	exe = string(b[:i])
	b = b[i:]
	// Skip the padding after the exec path.
	for len(b) > 0 && b[0] == 0 {
		b = b[1:]
	}
	args := make([]string, 0, argc)
	size := 0
	for len(args) < argc && len(b) > 0 {
		j := bytes.IndexByte(b, 0)
		if j < 0 {
			j = len(b)
		}
		args = append(args, string(b[:j]))
		size += j + 1
		if j == len(b) || size > maxCmdline {
			break
		}
		b = b[j+1:]
	}
	cmdline = joinArgs(args)
	if len(cmdline) > maxCmdline {
		cmdline = cmdline[:maxCmdline]
	}
	return exe, cmdline
}

func joinArgs(a []string) string {
	var bb bytes.Buffer
	for i, s := range a {
		if i > 0 {
			bb.WriteByte(' ')
		}
		bb.WriteString(s)
	}
	return bb.String()
}

// procCwd asks proc_info for PROC_PIDVNODEPATHINFO and returns the current
// directory's path.
func procCwd(pid int) string {
	var buf [sizeofVnodePath]byte
	r, _, e := syscall.Syscall6(syscall.SYS_PROC_INFO, procInfoPIDInfo, uintptr(pid), pidVnodePath, 0,
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if e != 0 || int(r) < offCdirPath+1 {
		return ""
	}
	return cString(buf[offCdirPath : offCdirPath+maxPath])
}

// kinfo returns the comm name and parent pid of pid from kern.proc.pid.
func kinfo(pid int) (comm string, ppid int, ok bool) {
	var buf [sizeofKinfoProc]byte
	n, err := sysctl([]int32{ctlKern, kernProc, kernProcPID, int32(pid)}, buf[:])
	// A missing process gives no error and zero bytes.
	if err != nil || n < sizeofKinfoProc {
		return "", 0, false
	}
	comm = cString(buf[offComm : offComm+lenComm])
	ppid = int(int32(binary.LittleEndian.Uint32(buf[offPpid : offPpid+4])))
	return comm, ppid, true
}

// chain returns the comm names of pid and up to maxParents parents.
func chain(pid int) []string {
	out := []string{}
	for i := 0; i <= maxParents && pid > 0; i++ {
		comm, ppid, ok := kinfo(pid)
		if !ok {
			break
		}
		out = append(out, comm)
		pid = ppid
	}
	return out
}

func cString(b []byte) string {
	if i := bytes.IndexByte(b, 0); i >= 0 {
		b = b[:i]
	}
	return string(b)
}
