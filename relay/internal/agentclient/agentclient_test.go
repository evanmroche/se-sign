package agentclient

import (
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRoundTrip(t *testing.T) {
	for name, c := range map[string]struct {
		answer string // what the agent writes after it read the message
		hang   bool   // the agent keeps the connection open
		reply  string
		err    string
	}{
		"reply":           {answer: "\x00\x00\x00\x02ab", reply: "ab"},
		"no answer":       {hang: true, err: ErrTimeout.Error()},
		"half an answer":  {answer: "\x00\x00\x00\x02a", hang: true, err: ErrTimeout.Error()},
		"closed":          {err: "EOF"},
		"empty reply":     {answer: "\x00\x00\x00\x00", err: "bad reply length"},
		"too large reply": {answer: "\x00\x04\x00\x01", err: "bad reply length"},
	} {
		t.Run(name, func(t *testing.T) {
			dir, err := os.MkdirTemp("/tmp", "ses") // macOS limits socket paths to 104 bytes
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(dir)
			l, err := net.Listen("unix", filepath.Join(dir, "s"))
			if err != nil {
				t.Fatal(err)
			}
			defer l.Close()
			got := make(chan string, 1)
			go func() {
				c1, err := l.Accept()
				if err != nil {
					return
				}
				defer c1.Close()
				in := make([]byte, 7)
				io.ReadFull(c1, in)
				got <- string(in)
				io.WriteString(c1, c.answer)
				if c.hang {
					io.Copy(io.Discard, c1) // until the client gives up
				}
			}()
			wait := 5 * time.Second
			if c.hang {
				wait = 100 * time.Millisecond
			}
			b, err := RoundTrip(l.Addr().String(), []byte("msg"), wait)
			if in := <-got; in != "\x00\x00\x00\x03msg" {
				t.Fatalf("the agent got %q", in)
			}
			if string(b) != c.reply || (err == nil) != (c.err == "") || (err != nil && !strings.Contains(err.Error(), c.err)) {
				t.Fatalf("reply %q, error %v", b, err)
			}
			if c.hang != errors.Is(err, ErrTimeout) {
				t.Fatalf("error %v", err)
			}
		})
	}
}
