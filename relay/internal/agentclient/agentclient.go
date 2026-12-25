// Package agentclient sends one message to an ssh-agent socket and reads the reply.
package agentclient

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"os"
	"time"

	"github.com/evanmroche/agent-sign/relay/internal/sshwire"
)

const maxReply = 256 << 10

// ErrTimeout means that the relay took the connection but sent no full reply in the wait.
var ErrTimeout = errors.New("the relay did not answer in time")

// RoundTrip sends one agent message on a new connection to sock and returns the reply, which
// has at least one byte. It waits at most wait for the reply.
func RoundTrip(sock string, msg []byte, wait time.Duration) ([]byte, error) {
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(wait))
	reply, err := exchange(c, msg)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return nil, ErrTimeout
	}
	return reply, err
}

func exchange(c net.Conn, msg []byte) ([]byte, error) {
	frame := sshwire.AppendUint32(make([]byte, 0, 4+len(msg)), uint32(len(msg)))
	if _, err := c.Write(append(frame, msg...)); err != nil {
		return nil, err
	}
	var lb [4]byte
	if _, err := io.ReadFull(c, lb[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(lb[:])
	if n == 0 || n > maxReply {
		return nil, errors.New("bad reply length from the agent")
	}
	reply := make([]byte, n)
	if _, err := io.ReadFull(c, reply); err != nil {
		return nil, err
	}
	return reply, nil
}
