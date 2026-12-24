package server

import (
	"context"
	"errors"
	"sync"

	"github.com/evanmroche/se-sign/relay/internal/apns"
)

// pushSeenState uses the field names of pushState in the code of team server.
type pushSeenState struct {
	reason string // "" after a success
	fails  int    // failures in a row
}

var stubPushes = struct {
	sync.Mutex
	m map[*Server]map[string]*pushSeenState
}{m: map[*Server]map[string]*pushSeenState{}}

// notePush is a stub so that this branch compiles and its callers can be tested. Team server
// has the real one in control.go (decision D7). Delete this file at merge, and change
// zz_stub_test.go as it says.
func (s *Server) notePush(device string, err error) {
	if errors.Is(err, context.Canceled) {
		return
	}
	stubPushes.Lock()
	if stubPushes.m[s] == nil {
		stubPushes.m[s] = map[string]*pushSeenState{}
	}
	p := stubPushes.m[s][device]
	if p == nil {
		p = &pushSeenState{}
		stubPushes.m[s][device] = p
	}
	if err == nil {
		*p = pushSeenState{}
	} else {
		p.reason = err.Error()
		p.fails++
	}
	stubPushes.Unlock()
	if errors.Is(err, apns.ErrUnregistered) {
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, d := range s.devices {
			if d.Device == device {
				d.APNsToken = ""
			}
		}
	}
}
