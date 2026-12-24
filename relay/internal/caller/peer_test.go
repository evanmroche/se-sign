//go:build linux || darwin

package caller

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestPeerUIDMatchesGet(t *testing.T) {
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
	c, err := net.Dial("unix", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	sc, err := l.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer sc.Close()
	uid, err := PeerUID(sc.(*net.UnixConn))
	if err != nil || int(uid) != os.Getuid() {
		t.Fatalf("uid %d, %v", uid, err)
	}
	info, err := Get(sc.(*net.UnixConn))
	if err != nil || info.UID != uid {
		t.Fatalf("Get gives uid %d, %v", info.UID, err)
	}
}
