package server

import (
	"encoding/base64"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"github.com/evanmroche/agent-sign/relay/internal/pushwire"
)

// Push modes and states.
const (
	pushDirect = "direct" // the relay sends to Apple itself
	pushNone   = "off"    // the config has no apns block. Also the state then.

	pushOK        = "ok"
	pushNoAddress = "no_address" // no token, or Apple said that it is dead
	pushFailing   = "failing"    // the last push failed
)

// PushInfo says how the relay sends banners to the device that asks.
type PushInfo struct {
	Mode string `json:"mode"`
	// Topic is the bundle ID of the app that this relay can push to.
	Topic string `json:"topic,omitempty"`
	State string `json:"state"`
	Error string `json:"error"` // why the last push failed, or ""
}

// AppReport is what an iPhone says about its build. It is for display and planning only.
type AppReport struct {
	Channel string `json:"channel"`
	Build   string `json:"build"`
	Ends    int64  `json:"ends"` // when the build stops working, or 0
}

var appChannels = []string{"xcode", "testflight", "appstore"}

// buildRE also takes a number alone: a build from Xcode can lack the part after the dot.
var buildRE = regexp.MustCompile(`^[1-9][0-9]{0,8}(\.[0-9]{1,4})?$`)

func (a AppReport) check() error {
	switch {
	case !slices.Contains(appChannels, a.Channel):
		return errors.New("app: unknown channel")
	case !buildRE.MatchString(a.Build):
		return errors.New("app: bad build number")
	case a.Ends < 0:
		return errors.New("app: bad end")
	}
	return nil
}

// parseNotifyKey reads the key that seals the pushes to a device. "" is no key: the app is older
// than the sealed push.
func parseNotifyKey(s string) ([]byte, error) {
	if s == "" {
		return nil, nil
	}
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || len(b) != pushwire.KeySize {
		return nil, errors.New("notify_key is not b64 of 32 bytes")
	}
	return b, nil
}

// pushInfoLocked describes the push to d.
func (s *Server) pushInfoLocked(d *Device) PushInfo {
	if s.cfg.APNs == nil {
		return PushInfo{Mode: pushNone, State: pushNone}
	}
	info := PushInfo{Mode: pushDirect, Topic: s.cfg.APNs.Topic, State: pushOK}
	if p := s.pushes[d.Device]; p != nil && p.reason != "" {
		info.State, info.Error = pushFailing, p.reason
	}
	if s.Push == nil {
		// PushProblem can hold the path of the key, so the device does not get it.
		info.State, info.Error = pushFailing, "the relay cannot load its APNs key. Run agent-sign health on it"
	}
	if d.APNsToken == "" {
		info.State = pushNoAddress
	}
	return info
}

// pushProblemsLocked lists what is wrong with the push to d.
func (s *Server) pushProblemsLocked(d *Device) []string {
	var out []string
	if s.cfg.APNs != nil && d.APNsToken == "" && d.PushOff == nil && !d.NoBanners && d.APNsEnv == "production" {
		// The desk never has a token. It says "development", so it does not get here.
		out = append(out, fmt.Sprintf("no banners for %q: the app has not sent its address", d.Device))
	}
	p := s.pushes[d.Device]
	if p == nil || p.reason == "" {
		return out
	}
	at := p.at.UTC().Format("2006-01-02 15:04Z")
	switch {
	case d.APNsToken == "":
		return append(out, fmt.Sprintf("push to device %q is off since %s: %s. Open the app on the device. If this line stays, check the apns block in the config, then pair the device again", d.Device, at, p.reason))
	case s.cfg.APNs != nil && s.cfg.APNs.Sandbox == nil && d.APNsEnv == "development" && strings.Contains(p.reason, "BadEnvironmentKey"):
		// Apple's page has BadEnvironmentKeyIdInToken. The servers also send BadEnvironmentKeyInToken.
		return append(out, fmt.Sprintf("%q runs a build from Xcode, and this relay has no sandbox key", d.Device))
	}
	return append(out, fmt.Sprintf("the last push to device %q failed at %s: %s", d.Device, at, p.reason))
}
