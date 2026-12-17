//go:build darwin

package caller

import (
	"encoding/binary"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// dialSelf opens a Unix socket pair inside this process and returns the
// accepted side.
func dialSelf(t *testing.T) *net.UnixConn {
	t.Helper()
	// t.TempDir can exceed the 104-byte socket path limit on macOS.
	dir, err := os.MkdirTemp("/tmp", "se-sign-caller-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	path := filepath.Join(dir, "s")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	d, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { d.Close() })
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c.(*net.UnixConn)
}

func TestGetSelf(t *testing.T) {
	info, err := Get(dialSelf(t))
	if err != nil {
		t.Fatal(err)
	}
	if int(info.PID) != os.Getpid() || int(info.UID) != os.Getuid() {
		t.Fatalf("got pid %d uid %d, want %d %d", info.PID, info.UID, os.Getpid(), os.Getuid())
	}
	if info.User == "" {
		t.Errorf("no user name")
	}
	exe, _ := os.Executable()
	if info.Exe != exe && filepath.Base(info.Exe) != filepath.Base(exe) {
		t.Errorf("exe %q, want %q", info.Exe, exe)
	}
	if !strings.HasPrefix(info.Cmdline, os.Args[0]) {
		t.Errorf("cmdline %q does not start with %q", info.Cmdline, os.Args[0])
	}
	wd, _ := os.Getwd()
	realWD, _ := filepath.EvalSymlinks(wd)
	if info.Cwd != wd && info.Cwd != realWD {
		t.Errorf("cwd %q, want %q", info.Cwd, wd)
	}
	if len(info.Chain) < 2 {
		t.Fatalf("chain too short: %v", info.Chain)
	}
	// The first two names must match what ps says about this process and its parent.
	for i, pid := range []int{os.Getpid(), os.Getppid()} {
		out, err := exec.Command("ps", "-o", "comm=", "-p", strconv.Itoa(pid)).Output()
		if err != nil {
			t.Skipf("ps: %v", err)
		}
		want := filepath.Base(strings.TrimSpace(string(out)))
		// p_comm holds at most 16 characters.
		if len(want) > 16 {
			want = want[:16]
		}
		if info.Chain[i] != want {
			t.Errorf("chain[%d] = %q, ps says %q (chain %v)", i, info.Chain[i], want, info.Chain)
		}
	}
}

func TestKinfoParent(t *testing.T) {
	_, ppid, ok := kinfo(os.Getpid())
	if !ok || ppid != os.Getppid() {
		t.Fatalf("ppid %d ok %v, want %d", ppid, ok, os.Getppid())
	}
	if _, _, ok := kinfo(0x7ffffff0); ok {
		t.Fatalf("a missing pid gave a result")
	}
}

func TestOtherUserProcess(t *testing.T) {
	// launchd (pid 1) runs as root. As a normal user the kernel refuses its
	// arguments and cwd, which must give empty fields, not a hang or a panic.
	if os.Getuid() == 0 {
		t.Skip("running as root")
	}
	exe, cmd := procArgs(1)
	if exe != "" || cmd != "" {
		t.Errorf("read root's args: %q %q", exe, cmd)
	}
	if cwd := procCwd(1); cwd != "" {
		t.Errorf("read root's cwd: %q", cwd)
	}
	if c := chain(1); len(c) != 1 || c[0] != "launchd" {
		t.Errorf("chain(1) = %v", c)
	}
}

func TestParseProcArgs(t *testing.T) {
	b := make([]byte, 4)
	binary.LittleEndian.PutUint32(b, 3)
	b = append(b, "/usr/bin/git\x00\x00\x00\x00git\x00commit\x00-S\x00HOME=/x\x00"...)
	exe, cmd := parseProcArgs(b)
	if exe != "/usr/bin/git" || cmd != "git commit -S" {
		t.Fatalf("got %q %q", exe, cmd)
	}
	// Truncated input must not panic.
	for i := 0; i < len(b); i++ {
		parseProcArgs(b[:i])
	}
	// A long command line is capped.
	long := make([]byte, 4)
	binary.LittleEndian.PutUint32(long, 2)
	long = append(long, "/bin/x\x00x\x00"...)
	long = append(long, strings.Repeat("a", 3*maxCmdline)...)
	long = append(long, 0)
	if _, cmd := parseProcArgs(long); len(cmd) > maxCmdline {
		t.Fatalf("cmdline not capped: %d", len(cmd))
	}
}

// TestGetChild checks a caller that is another process, with its own cwd.
func TestGetChild(t *testing.T) {
	// Apple's nc speaks -U. A Homebrew netcat earlier in PATH may not.
	const nc = "/usr/bin/nc"
	if _, err := os.Stat(nc); err != nil {
		t.Skip("no /usr/bin/nc")
	}
	dir, err := os.MkdirTemp("/tmp", "se-sign-caller-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	dir, _ = filepath.EvalSymlinks(dir)
	path := filepath.Join(dir, "s")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	l.(*net.UnixListener).SetDeadline(time.Now().Add(10 * time.Second))
	cmd := exec.Command(nc, "-U", path)
	cmd.Dir = dir
	stdin, _ := cmd.StdinPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { stdin.Close(); cmd.Process.Kill(); cmd.Wait() }()
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	info, err := Get(c.(*net.UnixConn))
	if err != nil {
		t.Fatal(err)
	}
	if int(info.PID) != cmd.Process.Pid {
		t.Fatalf("pid %d, want %d", info.PID, cmd.Process.Pid)
	}
	if info.Exe != nc || info.Cmdline != "nc -U "+path && info.Cmdline != nc+" -U "+path {
		t.Errorf("exe %q cmdline %q", info.Exe, info.Cmdline)
	}
	if info.Cwd != dir {
		t.Errorf("cwd %q, want %q", info.Cwd, dir)
	}
	if len(info.Chain) < 2 || info.Chain[0] != "nc" {
		t.Errorf("chain %v", info.Chain)
	}
}
