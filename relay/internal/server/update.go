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
	Version  string          `json:"version"`
	Commit   string          `json:"commit"`
	OS       string          `json:"os"`
	Started  int64           `json:"started"`
	Protocol int             `json:"protocol"`
	Update   UpdateInfo      `json:"update"`
	Devices  []DeviceVersion `json:"devices"`
}

// DeviceVersion is what a paired device said it runs, and when it last called.
type DeviceVersion struct {
	Device  string `json:"device"`
	Version string `json:"version"`
	Seen    int64  `json:"seen"`
}

func (s *Server) status() Status {
	st := Status{
		Version: s.Version, Commit: s.Commit, OS: runtime.GOOS, Started: s.started.Unix(),
		Protocol: protocol, Update: s.updateInfo(), Devices: []DeviceVersion{},
	}
	for _, d := range s.Devices() {
		st.Devices = append(st.Devices, DeviceVersion{d.Device, d.Version, d.Seen})
	}
	return st
}

// updateInfo reads the updater's state. No file means that updates are off. A bad file counts as
// off too, with the reason in Error: the relay must work without the updater.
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
	if err != nil || (u.Mode != updateOn && u.Mode != updateOff) || !slices.Contains(updateStates, u.State) {
		off.Error = "the relay cannot read the state of the updater"
		return off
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
	why := ""
	switch s.updateInfo().Mode {
	case updateLocal:
		why = "Agent Sign Desk on this Mac updates this relay"
	case updateOff:
		why = "automatic updates are off on this server. Turn them on there: sudo agent-sign-update enable <commit>"
	}
	if why != "" {
		s.Log.Printf("update refused: device=%q: %s", dev.Device, why)
		s.fail(w, path, http.StatusConflict, why)
		return
	}
	if err := s.startUpdate(dev); err != nil {
		s.Log.Printf("update: %v", err)
		s.fail(w, path, http.StatusInternalServerError, "the relay could not start the updater")
		return
	}
	s.writeJSON(w, path, http.StatusOK, s.status())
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
