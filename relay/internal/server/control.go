package server

import (
	"bufio"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io/fs"
	"net"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/evanmroche/se-sign/relay/internal/caller"
)

// The control socket protocol. The client sends one line: "pair", "unpair",
// "unpair <device>", "devices", or "status". The daemon answers with one JSON
// line and closes:
//
//	pair:    {"ok":true,"link":"sesign://pair?..."}
//	unpair:  {"ok":true}
//	devices: {"ok":true,"devices":[{"device":...,"transport_fp":...,"keys":[...],"push":true,"paired":...}]}
//	status:  {"ok":true,"pending":0}
//	error:   {"ok":false,"error":"<text>"}

// ControlReply is the daemon's answer on the control socket.
type ControlReply struct {
	OK      bool          `json:"ok"`
	Link    string        `json:"link,omitempty"`
	Devices *[]DeviceInfo `json:"devices,omitempty"`
	// Pending is the number of requests that wait for a device. Only status sets it.
	Pending *int   `json:"pending,omitempty"`
	Error   string `json:"error,omitempty"`
}

// DeviceInfo describes one paired device on the control socket.
type DeviceInfo struct {
	Device      string   `json:"device"`
	TransportFP string   `json:"transport_fp"`
	Keys        []string `json:"keys"`
	Push        bool     `json:"push"`
	Paired      int64    `json:"paired"`
}

// ServeControl accepts control connections until the listener closes.
func (s *Server) ServeControl(l net.Listener) error {
	for {
		c, err := l.Accept()
		if err != nil {
			return err
		}
		go s.handleControl(c)
	}
}

func (s *Server) handleControl(c net.Conn) {
	defer c.Close()
	c.SetDeadline(time.Now().Add(10 * time.Second))
	reply := func(r ControlReply) {
		b, _ := json.Marshal(r)
		c.Write(append(b, '\n'))
	}
	// Only root and the relay's own user may pair or unpair. The socket mode
	// (0600) enforces this too.
	if uc, ok := c.(*net.UnixConn); ok && caller.Supported {
		info, err := caller.Get(uc)
		if err != nil || (info.UID != 0 && int(info.UID) != os.Getuid()) {
			reply(ControlReply{Error: "not allowed"})
			return
		}
	}
	line, err := bufio.NewReader(c).ReadString('\n')
	if err != nil {
		reply(ControlReply{Error: "no command"})
		return
	}
	cmd := strings.TrimRight(line, "\r\n")
	switch {
	case cmd == "pair":
		link, err := s.NewPairLink()
		if err != nil {
			reply(ControlReply{Error: err.Error()})
			return
		}
		reply(ControlReply{OK: true, Link: link})
	case cmd == "unpair":
		if err := s.Unpair(); err != nil {
			reply(ControlReply{Error: err.Error()})
			return
		}
		reply(ControlReply{OK: true})
	case strings.HasPrefix(cmd, "unpair "):
		// The device name may hold spaces ("16 Pro"), so it is the rest of the line.
		if err := s.UnpairDevice(strings.TrimPrefix(cmd, "unpair ")); err != nil {
			reply(ControlReply{Error: err.Error()})
			return
		}
		reply(ControlReply{OK: true})
	case cmd == "devices":
		list := s.Devices()
		reply(ControlReply{OK: true, Devices: &list})
	case cmd == "status":
		n := s.PendingCount()
		reply(ControlReply{OK: true, Pending: &n})
	default:
		reply(ControlReply{Error: "unknown command"})
	}
}

// PendingCount returns the number of requests that wait for a device. The updater
// restarts the relay only when it is 0, because a restart fails pending requests.
func (s *Server) PendingCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, r := range s.reqs {
		if r.State == StatePending {
			n++
		}
	}
	return n
}

// NewPairLink makes a new one-time code, valid 10 minutes, that replaces any
// earlier one, and returns the sesign://pair link.
func (s *Server) NewPairLink() (string, error) {
	code := make([]byte, 16)
	if _, err := rand.Read(code); err != nil {
		return "", err
	}
	s.mu.Lock()
	s.code = code
	s.codeExp = s.Now().Add(pairCodeLifetime)
	s.mu.Unlock()
	enc := base64.RawURLEncoding
	link := "sesign://pair?v=1" +
		"&name=" + url.QueryEscape(s.cfg.Name) +
		"&url=" + url.QueryEscape(s.cfg.URL) +
		"&key=" + enc.EncodeToString(s.pub) +
		"&code=" + enc.EncodeToString(code)
	if s.cfg.LocalURL != "" {
		link += "&local=" + url.QueryEscape(s.cfg.LocalURL)
	}
	s.Log.Printf("pair: new code, valid 10 minutes")
	return link, nil
}

// Unpair removes every device. The agent then lists no keys.
func (s *Server) Unpair() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	err := os.Remove(s.pairingPath())
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	s.devices = nil
	s.code = nil
	s.failAllLocked("unpaired")
	s.prunePresenceLocked()
	s.Log.Printf("unpaired every device")
	return nil
}

// UnpairDevice removes the device with this name and fails its pending
// requests. The other devices stay.
func (s *Server) UnpairDevice(name string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var next, gone []*Device
	for _, d := range s.devices {
		if d.Device == name {
			gone = append(gone, d)
		} else {
			next = append(next, d)
		}
	}
	if len(gone) == 0 {
		return errors.New("no paired device has that name")
	}
	if err := saveDevices(s.pairingPath(), next); err != nil {
		return err
	}
	s.devices = next
	s.code = nil
	for _, d := range gone {
		s.failDeviceLocked(d, "unpaired")
	}
	s.prunePresenceLocked()
	s.Log.Printf("unpaired device=%q", name)
	return nil
}

// Devices describes the paired devices, in pairing order.
func (s *Server) Devices() []DeviceInfo {
	s.mu.Lock()
	ds := s.devices
	s.mu.Unlock()
	out := make([]DeviceInfo, 0, len(ds))
	for _, d := range ds {
		names := make([]string, 0, len(d.keys))
		for _, k := range d.keys {
			names = append(names, k.name)
		}
		out = append(out, DeviceInfo{
			Device:      d.Device,
			TransportFP: d.transportFP(),
			Keys:        names,
			Push:        d.APNsToken != "",
			Paired:      d.Paired,
		})
	}
	return out
}
