package server

import (
	"bufio"
	"cmp"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"strings"
	"time"
	"unicode"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/caller"
)

// The control socket protocol. The client sends one line: "pair", "unpair",
// "unpair <device>", "devices", "status", or "health". The daemon answers with
// one JSON line and closes:
//
//	pair:    {"ok":true,"link":"agentsign://pair?...","rk":"<16 hex characters>"}
//	unpair:  {"ok":true}
//	devices: {"ok":true,"devices":[{"device":...,"transport_fp":...,"keys":[...],"push":true,"paired":...,
//	          "version":"1.4.0+<commit>","seen":...,"seen_saved":true,"push_ok":false,"push_at":...,"push_error":"<text>"}]}
//	status:  {"ok":true,"pending":0,"version":"1.4.0+<commit>","update":{"mode":"on","state":"idle",...}}
//	health:  {"ok":true,"problems":["<text>",...]}
//	error:   {"ok":false,"error":"<text>"}

// ControlReply is the daemon's answer on the control socket.
type ControlReply struct {
	OK   bool   `json:"ok"`
	Link string `json:"link,omitempty"`
	// RK is the relay's short identity, which the app shows before and after a pairing. Only
	// pair sets it.
	RK      string        `json:"rk,omitempty"`
	Devices *[]DeviceInfo `json:"devices,omitempty"`
	// Pending is the number of requests that wait for a device. Only status sets it.
	Pending *int `json:"pending,omitempty"`
	// Version is the relay's own, and Update is the updater's state. Only status sets them.
	Version string      `json:"version,omitempty"`
	Update  *UpdateInfo `json:"update,omitempty"`
	// Problems lists what is known to be wrong. Only health sets it.
	Problems *[]string `json:"problems,omitempty"`
	Error    string    `json:"error,omitempty"`
}

// DeviceInfo describes one paired device on the control socket.
type DeviceInfo struct {
	Device      string   `json:"device"`
	TransportFP string   `json:"transport_fp"`
	Keys        []string `json:"keys"`
	Push        bool     `json:"push"`
	Paired      int64    `json:"paired"`
	Version     string   `json:"version"` // "" before its first call
	Seen        int64    `json:"seen"`    // its last call, or 0 before its first call
	// SeenSaved says that Seen comes from pairing.json: the device has not called since the
	// relay started, and its last call can be later than Seen.
	SeenSaved bool `json:"seen_saved,omitempty"`
	// The last push to this device since the relay started. Left out when there was none.
	PushOK    *bool  `json:"push_ok,omitempty"`
	PushAt    int64  `json:"push_at,omitempty"`
	PushError string `json:"push_error,omitempty"`
}

// ServeControl accepts control connections until the listener closes.
func (s *Server) ServeControl(l net.Listener) error {
	return s.acceptLoop(l, "control", s.handleControl)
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
		reply(ControlReply{OK: true, Link: link, RK: s.RK()})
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
		u := s.updateInfo()
		reply(ControlReply{OK: true, Pending: &n, Version: s.Version + "+" + s.Commit, Update: &u})
	case cmd == "health":
		list := s.Problems()
		reply(ControlReply{OK: true, Problems: &list})
	default:
		reply(ControlReply{Error: "unknown command"})
	}
}

// PendingCount returns the number of requests that wait for a device. The updater
// restarts the relay only when it is 0, because a restart fails pending requests.
func (s *Server) PendingCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.expireLocked(s.Now())
	n := 0
	for _, r := range s.reqs {
		if r.State == StatePending {
			n++
		}
	}
	return n
}

// NewPairLink makes a new one-time code, valid 10 minutes, that replaces any
// earlier one, and returns the agentsign://pair link.
func (s *Server) NewPairLink() (string, error) {
	if p := s.cfg.pairProblem(); p != "" {
		return "", errors.New("the app would refuse the link. Fix the config and restart the relay: " + p)
	}
	code := make([]byte, 16)
	if _, err := rand.Read(code); err != nil {
		return "", err
	}
	s.mu.Lock()
	s.code = code
	// Round(0) drops the monotonic clock, which stops while the machine sleeps.
	s.codeExp = s.Now().Round(0).Add(pairCodeLifetime)
	s.mu.Unlock()
	enc := base64.RawURLEncoding
	link := "agentsign://pair?v=1" +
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
	s.code = nil
	err := s.removeLocked(s.devices)
	s.failAllLocked("unpaired")
	s.Log.Printf("unpaired every device")
	return err
}

// UnpairDevice removes the device with this name and fails its pending
// requests. The other devices stay.
func (s *Server) UnpairDevice(name string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var gone []*Device
	for _, d := range s.devices {
		if d.Device == name {
			gone = append(gone, d)
		}
	}
	// An earlier unpair removed the device but could not save that. Save again, unless the
	// sweeper did so in the meantime.
	if len(gone) == 0 && !s.blocked[name] {
		return errors.New("no paired device has that name")
	}
	s.code = nil
	var err error
	if len(gone) > 0 || s.unsaved {
		err = s.removeLocked(gone)
	}
	if err == nil {
		delete(s.blocked, name)
	}
	s.Log.Printf("unpaired device=%q", name)
	return err
}

// removeLocked takes devices out and fails their pending requests. A removal
// must work on a full disk, so memory changes even when the save fails.
func (s *Server) removeLocked(gone []*Device) error {
	drop := map[*Device]bool{}
	for _, d := range gone {
		drop[d] = true
	}
	var next []*Device
	for _, d := range s.devices {
		if !drop[d] {
			next = append(next, d)
		}
	}
	err := s.applyLocked(next)
	s.devices = next
	for _, d := range gone {
		s.failDeviceLocked(d, "unpaired")
		delete(s.pushes, d.Device)
		if err != nil {
			s.blocked[d.Device] = true
		}
	}
	s.prunePresenceLocked()
	if err != nil {
		return fmt.Errorf("the device is blocked now, but the relay could not save that, so a restart would bring it back. Free disk space and run the command again: %w", err)
	}
	return nil
}

// Devices describes the paired devices, in pairing order.
func (s *Server) Devices() []DeviceInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]DeviceInfo, 0, len(s.devices))
	for _, d := range s.devices {
		names := make([]string, 0, len(d.keys))
		for _, k := range d.keys {
			names = append(names, k.name)
		}
		info := DeviceInfo{
			Device:      d.Device,
			TransportFP: d.transportFP(),
			Keys:        names,
			Push:        d.APNsToken != "",
			Paired:      d.Paired,
			Version:     d.Version,
			Seen:        *d.lastCall,
			SeenSaved:   *d.lastCall != 0 && *d.lastCall < s.started.Unix(),
		}
		if p := s.pushes[d.Device]; p != nil {
			ok := p.reason == ""
			info.PushOK, info.PushAt, info.PushError = &ok, p.at.Unix(), p.reason
		}
		out = append(out, info)
	}
	return out
}

// Problems lists what the relay knows to be wrong, one line each. An empty list
// means that no problem is known.
func (s *Server) Problems() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []string{}
	if s.PushProblem != "" {
		out = append(out, s.PushProblem)
	}
	if s.unsaved {
		out = append(out, "pairing.json does not hold the last change. Check the disk space and the folder "+s.stateDir)
	}
	for _, d := range s.devices {
		p := s.pushes[d.Device]
		if p == nil || p.reason == "" {
			continue
		}
		at := p.at.UTC().Format("2006-01-02 15:04Z")
		if d.APNsToken == "" {
			out = append(out, fmt.Sprintf("push to device %q is off since %s: %s. Open the app on the device. If this line stays, check the apns block in the config, then pair the device again", d.Device, at, p.reason))
		} else {
			out = append(out, fmt.Sprintf("the last push to device %q failed at %s: %s", d.Device, at, p.reason))
		}
	}
	out = append(out, s.renamedLocked()...)
	return append(out, s.cfg.Warnings()...)
}

// pushState is the last push result of one device. It lives in memory only, but
// Device.PushOff keeps a failure that ended push.
type pushState struct {
	at     time.Time
	reason string // "" after a success
	fails  int    // failures in a row
}

// pushAlertAfter failures in a row send one ntfy message.
const pushAlertAfter = 3

// notePush records the result of an alert push to a device. When Apple says that the
// token is dead, it drops the token. It ignores the result when the device has another token
// by now: an old token's result says nothing about the new one. Call it without s.mu.
func (s *Server) notePush(to pushTo, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	// The check and the change need one lock: the device can post a new token at any time.
	var d *Device
	for _, x := range s.devices {
		if x.Device == to.device && x.APNsToken == to.token && x.APNsEnv == to.env {
			d = x
		}
	}
	if d == nil {
		return
	}
	p := s.pushes[d.Device]
	if p == nil {
		p = &pushState{}
		s.pushes[d.Device] = p
	}
	p.at, p.reason = s.Now(), pushReason(err)
	if err == nil {
		p.fails = 0
		return
	}
	p.fails++
	alert := p.fails == pushAlertAfter
	if errors.Is(err, apns.ErrUnregistered) && d.APNsToken != "" {
		nd := *d
		nd.APNsToken = ""
		nd.PushOff = &pushOff{At: p.at.Unix(), Reason: p.reason}
		next := s.swappedLocked(d, &nd)
		s.applyLocked(next)
		s.publishLocked(next, d, &nd)
		s.Log.Printf("push off for device=%q: Apple says that its token is not valid any more", d.Device)
		alert = true
	}
	if alert && s.Notify != nil {
		go s.Notify("Agent Sign on " + s.cfg.Name + ": push to a paired device fails. Run agent-sign health on the relay.")
	}
}

// pushReason is a short, one-line text for a push error. Package apns keeps the device token
// out of its errors.
func pushReason(err error) string {
	if err == nil {
		return ""
	}
	return cmp.Or(oneLine(err.Error()), "unknown error")
}

// oneLine cuts text to a short line with no control characters.
func oneLine(text string) string {
	return clip(strings.Map(func(c rune) rune {
		if unicode.IsControl(c) {
			return ' '
		}
		return c
	}, text), 200)
}
