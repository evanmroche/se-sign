package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/http"
	"os"
	"runtime"
	"slices"
	"strconv"
	"time"
)

// Update modes.
const (
	updateOff   = "off"   // nobody turned the updater on
	updateOn    = "on"    // the updater on this server installs releases
	updateLocal = "local" // the desk on this Mac installs the relay
)

// updateStates are the states that the updater can report.
var updateStates = []string{"idle", "checking", "building", "waiting", "installing", "failed", "not_release"}

// badUpdateState is UpdateInfo.Error when the state file is there, but the relay cannot use it.
const badUpdateState = "the relay cannot read the state of the updater"

// updateEvery is the least time between two starts of the updater.
const updateEvery = 10 * time.Minute

// UpdateInfo is the updater's state. The updater writes it to Server.UpdateState as JSON.
type UpdateInfo struct {
	Mode    string `json:"mode"`
	State   string `json:"state"`
	Target  string `json:"target"`  // the commit that the updater works on, or ""
	Error   string `json:"error"`   // why the last try failed, or ""
	Checked int64  `json:"checked"` // the end of the last check, or 0
}

// Status is the answer of GET /v1/status and POST /v1/update.
type Status struct {
	Version  string     `json:"version"`
	Commit   string     `json:"commit"`
	OS       string     `json:"os"`
	Started  int64      `json:"started"`
	Protocol int        `json:"protocol"`
	Update   UpdateInfo `json:"update"`
	// Pending counts the open requests of every device, so the desk can wait before it updates one.
	Pending int             `json:"pending"`
	Devices []DeviceVersion `json:"devices"`
	// Push is for the device that asks.
	Push PushInfo `json:"push"`
}

// DeviceVersion is what a paired device said it runs, and when it last called. A Seen before
// Status.Started comes from pairing.json: the device can have called later than that.
type DeviceVersion struct {
	Device  string `json:"device"`
	Version string `json:"version"`
	Seen    int64  `json:"seen"`
	*AppReport
}

// status is the answer to a call of dev.
func (s *Server) status(dev *Device) Status {
	st := Status{
		Version: s.Version, Commit: s.Commit, OS: runtime.GOOS, Started: s.started.Unix(),
		Protocol: protocol, Update: s.updateInfo(), Pending: s.PendingCount(), Devices: []DeviceVersion{},
	}
	for _, d := range s.Devices() {
		st.Devices = append(st.Devices, DeviceVersion{d.Device, d.Version, d.Seen, d.App})
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st.Push = s.pushInfoLocked(dev)
	return st
}

// updateInfo reads the updater's state. No file means that updates are off. A bad file gives the
// same mode, with badUpdateState in Error: the relay must work without the updater.
func (s *Server) updateInfo() UpdateInfo {
	if s.UpdateState == "" {
		return UpdateInfo{Mode: updateLocal, State: "idle"}
	}
	off := UpdateInfo{Mode: updateOff, State: "idle"}
	b, err := os.ReadFile(s.UpdateState)
	if errors.Is(err, fs.ErrNotExist) {
		return off
	}
	var u UpdateInfo
	if err == nil {
		err = json.Unmarshal(b, &u)
	}
	if err != nil || (u.Mode != updateOn && u.Mode != updateOff) || u.State == "" {
		off.Error = badUpdateState
		return off
	}
	if !slices.Contains(updateStates, u.State) {
		// A later updater can have more states. The devices know only these.
		u.State = "checking"
	}
	u.Target, u.Error = clip(u.Target, 64), oneLine(u.Error)
	return u
}

// handleUpdate asks the updater to check for a release now. The call names no release, and the
// relay has no rights to install one: it only writes a file, and systemd starts the updater.
func (s *Server) handleUpdate(w http.ResponseWriter, path string, dev *Device, body []byte) {
	if len(body) != 0 {
		s.fail(w, path, http.StatusBadRequest, "the body must be empty")
		return
	}
	why, code := "", http.StatusConflict
	switch u := s.updateInfo(); {
	case u.Mode == updateLocal:
		why = "Agent Sign Desk on this Mac updates this relay"
	case u.Error == badUpdateState:
		// Updates can be on, so this is not the refusal below. A check writes the file again.
		why, code = badUpdateState+". Run on the server: sudo agent-sign-update now", http.StatusInternalServerError
	case u.Mode == updateOff:
		why = "automatic updates are off on this server. Turn them on there: sudo agent-sign-update enable <commit>"
	}
	if why != "" {
		s.Log.Printf("update refused: device=%q: %s", dev.Device, why)
		s.fail(w, path, code, why)
		return
	}
	if err := s.startUpdate(dev); err != nil {
		s.Log.Printf("update: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "the relay could not start the updater")
		return
	}
	s.writeJSON(w, path, http.StatusOK, s.status(dev))
}

// startUpdate writes the file that starts the updater, at most once in updateEvery.
func (s *Server) startUpdate(dev *Device) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	// Wall clock, and both ways, like the rate limit.
	now := s.Now().Round(0)
	if now.Sub(s.lastUpdate).Abs() < updateEvery {
		s.Log.Printf("update: device=%q asked again. The updater started %s ago", dev.Device, now.Sub(s.lastUpdate).Round(time.Second))
		return nil
	}
	if err := os.WriteFile(s.UpdateRequest, []byte(strconv.FormatInt(now.Unix(), 10)+"\n"), 0o600); err != nil {
		return fmt.Errorf("device=%q: %w", dev.Device, err)
	}
	s.lastUpdate = now
	s.Log.Printf("update: device=%q asked for a check. The updater starts", dev.Device)
	return nil
}
