package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestTrimLog(t *testing.T) {
	dir := t.TempDir()
	line := strings.Repeat("x", 99) + "\n"
	big := strings.Repeat(line, logMax/100+1)
	for _, c := range []struct {
		name, text string
		flags      int
		other, cut bool
	}{
		{name: "large", text: big, flags: os.O_APPEND, cut: true},
		{name: "large without O_APPEND", text: big, cut: true},
		{name: "small", text: line, flags: os.O_APPEND},
		{name: "another file", text: big, flags: os.O_APPEND, other: true},
	} {
		t.Run(c.name, func(t *testing.T) {
			path := filepath.Join(dir, c.name)
			if err := os.WriteFile(path, []byte(c.text+"last\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			before, _ := os.Stat(path)
			out, err := os.OpenFile(path, os.O_WRONLY|c.flags, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer out.Close()
			if c.flags == 0 {
				out.Seek(0, 2)
			}
			log := path
			if c.other {
				log = filepath.Join(dir, "none")
				if err := os.WriteFile(log, []byte(big), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if err := trimLog(log, out); err != nil {
				t.Fatal(err)
			}
			if _, err := out.WriteString("next\n"); err != nil {
				t.Fatal(err)
			}
			b, _ := os.ReadFile(path)
			got := string(b)
			if !strings.HasSuffix(got, line+"last\nnext\n") || !strings.HasPrefix(got, line) {
				t.Fatalf("the log starts with %q and ends with %q", got[:20], got[len(got)-20:])
			}
			if cut := len(got) <= logKeep+10; c.cut != cut && c.text == big {
				t.Fatalf("%d bytes left", len(got))
			}
			if after, _ := os.Stat(path); !os.SameFile(before, after) {
				t.Fatal("the log is another file now")
			}
		})
	}
}

// A relay that cannot start is started again and again, so the cut comes before every error.
func TestServeCutsTheDefaultLogFirst(t *testing.T) {
	if defaultLog() == "" {
		t.Skip("SKIP: no default log file on this system")
	}
	home := t.TempDir()
	t.Setenv("HOME", home)
	path := defaultLog()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(strings.Repeat("x\n", logMax)), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	c := (&relayProc{t: t}).command("serve", "-config", filepath.Join(home, "none"))
	c.Stderr = out
	if err := c.Run(); err == nil {
		t.Fatal("serve ran without a config")
	}
	if fi, _ := os.Stat(path); fi.Size() > logKeep+1000 {
		t.Fatalf("%d bytes left", fi.Size())
	}
}
