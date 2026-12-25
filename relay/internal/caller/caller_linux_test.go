//go:build linux

package caller

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestGetSelf(t *testing.T) {
	path := filepath.Join(t.TempDir(), "s")
	l, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	go func() {
		c, err := net.Dial("unix", path)
		if err == nil {
			defer c.Close()
			buf := make([]byte, 1)
			c.Read(buf)
		}
	}()
	c, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	info, err := Get(c.(*net.UnixConn))
	if err != nil {
		t.Fatal(err)
	}
	if int(info.PID) != os.Getpid() || int(info.UID) != os.Getuid() {
		t.Fatalf("got pid %d uid %d", info.PID, info.UID)
	}
	if len(info.Chain) == 0 || info.Exe == "" {
		t.Fatalf("missing chain or exe: %+v", info)
	}
}

// TestChainLength: the phone needs the programs far above git to name the agent.
func TestChainLength(t *testing.T) {
	// Each shell runs the next one and waits for it. The last one prints its pid.
	nested := `n=$1; if [ "$n" -gt 0 ]; then sh "$0" $((n-1)); :; else echo $$; read x; fi`
	file := filepath.Join(t.TempDir(), "nest")
	if err := os.WriteFile(file, []byte(nested), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("sh", file, "11")
	in, _ := cmd.StdinPipe()
	out, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { in.Close(); cmd.Wait() }()
	var pid int
	if _, err := fmt.Fscan(out, &pid); err != nil {
		t.Fatal(err)
	}
	c := chain(pid)
	if len(c) != 9 {
		t.Fatalf("%d programs, want 9: %v", len(c), c)
	}
	for _, name := range c {
		if name != "sh" {
			t.Errorf("chain %v", c)
			break
		}
	}
}
