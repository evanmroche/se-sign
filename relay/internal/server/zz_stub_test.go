package server

// pushSeen returns the push state that notePush keeps for a device, or known=false when it
// has none. This version reads the stub. At merge, replace the body with:
//
//	h.s.mu.Lock()
//	defer h.s.mu.Unlock()
//	p := h.s.pushes[device]
//	if p == nil {
//		return "", 0, false
//	}
//	return p.reason, p.fails, true
func (h *harness) pushSeen(device string) (reason string, fails int, known bool) {
	stubPushes.Lock()
	defer stubPushes.Unlock()
	p := stubPushes.m[h.s][device]
	if p == nil {
		return "", 0, false
	}
	return p.reason, p.fails, true
}
