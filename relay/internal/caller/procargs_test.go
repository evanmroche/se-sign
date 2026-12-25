package caller

import (
	"encoding/binary"
	"strings"
	"testing"
)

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
	long = append(long, "/bin/x\x00\x00x\x00"...)
	long = append(long, strings.Repeat("a", 3*maxCmdline)...)
	long = append(long, 0)
	if _, cmd := parseProcArgs(long); len(cmd) > maxCmdline {
		t.Fatalf("cmdline not capped: %d", len(cmd))
	}
}

// An empty argument counts as an argument. The environment never becomes one.
func TestParseProcArgsEmptyArguments(t *testing.T) {
	for _, c := range []struct {
		argc      uint32
		in        string
		exe, want string
	}{
		{2, "/usr/bin/tool\x00\x00\x00\x00arg1\x00TOKEN=x\x00", "/usr/bin/tool", " arg1"},
		{1, "/usr/bin/tool\x00\x00\x00\x00TOKEN=x\x00", "/usr/bin/tool", ""},
		{3, "/usr/bin/tool\x00\x00\x00a\x00\x00b\x00TOKEN=x\x00", "/usr/bin/tool", "a  b"},
		// The path and its NUL fill 8 bytes: there is no more padding.
		{2, "/bin/ls\x00ls\x00-l\x00TOKEN=x\x00", "/bin/ls", "ls -l"},
		// Not the padding we know.
		{1, "/bin/x\x00TOKEN=x\x00", "/bin/x", ""},
	} {
		b := binary.LittleEndian.AppendUint32(nil, c.argc)
		if exe, cmd := parseProcArgs(append(b, c.in...)); exe != c.exe || cmd != c.want {
			t.Errorf("%q: got %q %q, want %q %q", c.in, exe, cmd, c.exe, c.want)
		}
	}
}
