//go:build darwin

package caller

import (
	"fmt"
	"io"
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
// accepted side. It first gives the other side to then.
func dialSelf(t *testing.T, then ...func(net.Conn)) *net.UnixConn {
	t.Helper()
	// t.TempDir can exceed the 104-byte socket path limit on macOS.
	dir, err := os.MkdirTemp("/tmp", "agent-sign-caller-")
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
	for _, f := range then {
		f(d)
	}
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

// TestGetChild checks a caller that is another process, with its own cwd.
func TestGetChild(t *testing.T) {
	// Apple's nc speaks -U. A Homebrew netcat earlier in PATH may not.
	const nc = "/usr/bin/nc"
	if _, err := os.Stat(nc); err != nil {
		t.Skip("no /usr/bin/nc")
	}
	dir, err := os.MkdirTemp("/tmp", "agent-sign-caller-")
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

// TestGetChildEmptyArgv0 checks the padding rule of parseProcArgs against the real kernel: an
// empty argv[0] must not make the parser read the environment.
func TestGetChildEmptyArgv0(t *testing.T) {
	cmd := exec.Command("/bin/sleep")
	cmd.Args = []string{"", "30"}
	cmd.Env = []string{"AGENT_SIGN_TEST_ENV=1"}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { cmd.Process.Kill(); cmd.Wait() }()
	exe, cmdline := procArgs(cmd.Process.Pid)
	if exe != "/bin/sleep" || cmdline != " 30" {
		t.Fatalf("exe %q cmdline %q", exe, cmdline)
	}
}

// TestMain lets a test start this binary as a program that copies its input. The kernel hides
// the environment of the programs of macOS, so they cannot stand in for it.
func TestMain(m *testing.M) {
	if os.Getenv("AGENT_SIGN_TEST_CAT") == "1" {
		io.Copy(os.Stdout, os.Stdin)
		return
	}
	os.Exit(m.Run())
}

// startCat runs name, a path of this binary, and waits until it copies its input. The new
// process image is then in place.
func startCat(t *testing.T, name string, env []string, args ...string) int {
	t.Helper()
	cmd := exec.Command(name, args...)
	cmd.Env = append([]string{"AGENT_SIGN_TEST_CAT=1"}, env...)
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cmd.Process.Kill(); cmd.Wait() })
	if _, err := in.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	if _, err := out.Read(make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	return cmd.Process.Pid
}

// The kernel gives only the end of the arguments and the environment when the buffer is too
// small. An argument or a secret from the environment then looks like the exec path.
func TestProcArgsLong(t *testing.T) {
	many := func(format string, bytes int) []string {
		out := make([]string, bytes/1000)
		for i := range out {
			out[i] = fmt.Sprintf(format, i) + strings.Repeat("y", 985)
		}
		return out
	}
	cat := os.Args[0]
	for _, c := range []struct {
		name      string
		args, env int
	}{
		{"arguments", 600_000, 0},
		{"environment", 0, 600_000},
		// Close to ARG_MAX (1 MiB), because the pointers count too.
		{"both", 500_000, 500_000},
	} {
		t.Run(c.name, func(t *testing.T) {
			pid := startCat(t, cat, many("TOKEN%d=", c.env), many("arg%d", c.args)...)
			exe, cmdline := procArgs(pid)
			if exe != cat || !strings.HasPrefix(cmdline, cat) {
				t.Fatalf("exe %.60q cmdline %.60q", exe, cmdline)
			}
			if strings.Contains(cmdline, "TOKEN") || len(cmdline) > maxCmdline {
				t.Fatalf("cmdline of %d bytes: %.60q", len(cmdline), cmdline)
			}
		})
	}
}

func TestProcArgsSpacesAndUnicode(t *testing.T) {
	name := filepath.Join(t.TempDir(), "ä b", "日本 tool")
	if err := os.Mkdir(filepath.Dir(name), 0o700); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, b, 0o700); err != nil {
		t.Fatal(err)
	}
	pid := startCat(t, name, nil, "c d", "ü")
	if exe, cmdline := procArgs(pid); exe != name || cmdline != name+" c d ü" {
		t.Errorf("exe %q cmdline %q", exe, cmdline)
	}
	if c := chain(pid); len(c) < 2 || c[0] != "日本 tool" {
		t.Errorf("chain %q", c)
	}
}

// The kernel forgets the pid of a peer that has closed the socket. Such a caller is refused.
func TestGetPeerThatEnded(t *testing.T) {
	c := dialSelf(t, func(peer net.Conn) { peer.Close() })
	if info, err := Get(c); err == nil {
		t.Fatalf("a caller that is gone gave %+v", info)
	}
	if _, err := PeerUID(c); err == nil {
		t.Fatal("a caller that is gone gave a uid")
	}
}
