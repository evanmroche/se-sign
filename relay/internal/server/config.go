package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"unicode"
)

// Config is /etc/agent-sign/config.json. It holds no secrets.
type Config struct {
	Name string `json:"name"`
	URL  string `json:"url"`
	// LocalURL is the relay's own loopback address, for a desk app on the same
	// Mac (design: "Offline fallback"). The pairing link carries it. Optional.
	LocalURL       string      `json:"local_url"`
	Listen         string      `json:"listen"`
	AllowFrom      []string    `json:"allow_from"`
	APNs           *APNsConfig `json:"apns"`
	NtfyURL        string      `json:"ntfy_url"`
	TimeoutSeconds int         `json:"timeout_seconds"`
	Rate           RateConfig  `json:"rate"`
}

// APNsConfig names the push key and the app it pushes to.
type APNsConfig struct {
	KeyFile string `json:"key_file"`
	KeyID   string `json:"key_id"`
	TeamID  string `json:"team_id"`
	Topic   string `json:"topic"`
	// Sandbox is the key for builds from Xcode. Without it, the key above serves them too. A relay
	// from before this field does not start with it: take it out before a rollback.
	Sandbox *APNsKey `json:"sandbox"`
}

// APNsKey is one more key of the same team.
type APNsKey struct {
	KeyFile string `json:"key_file"`
	KeyID   string `json:"key_id"`
}

// RateConfig caps how many requests the relay creates in a window.
type RateConfig struct {
	Max           int `json:"max"`
	WindowSeconds int `json:"window_seconds"`
}

// LoadConfig reads and checks a config file. Unknown fields are an error, so a
// typo does not silently drop a setting.
func LoadConfig(path string) (Config, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return Config{}, err
	}
	var c Config
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return Config{}, fmt.Errorf("config %s: %w", path, err)
	}
	if _, err := dec.Token(); err != io.EOF {
		return Config{}, fmt.Errorf("config %s: text after the JSON object", path)
	}
	if err := c.Check(); err != nil {
		return Config{}, fmt.Errorf("config %s: %w", path, err)
	}
	// Here and not in Check, because tests use shorter times.
	if c.TimeoutSeconds < minTimeout || c.TimeoutSeconds > maxTimeout {
		return Config{}, fmt.Errorf("config %s: timeout_seconds is %d. It must be from %d to %d, because the clients stop waiting after 75 seconds",
			path, c.TimeoutSeconds, minTimeout, maxTimeout)
	}
	return c, nil
}

// The range of timeout_seconds. agent-sign cert waits 75 seconds, so a longer time
// would let the owner approve a request that nobody waits for.
const (
	minTimeout = 10
	maxTimeout = 70
)

// Upper limits of the rate values. They only keep the numbers from overflowing.
const (
	maxRate       = 1_000_000
	maxRateWindow = 366 * 24 * 60 * 60 // seconds
)

// Check fills in defaults and refuses a config that cannot work.
func (c *Config) Check() error {
	if c.Name == "" {
		return errors.New("name is empty")
	}
	if strings.ContainsFunc(c.Name, unicode.IsControl) {
		return errors.New("name has a control character")
	}
	if u, err := url.Parse(c.URL); err != nil || u.Scheme == "" || u.Host == "" {
		return errors.New("url is not an absolute URL")
	}
	if c.Listen == "" {
		return errors.New("listen is empty")
	}
	if c.LocalURL != "" {
		if err := CheckLocalURL(c.LocalURL); err != nil {
			return fmt.Errorf("local_url: %w", err)
		}
		if !localMatchesListen(c.LocalURL, c.Listen) {
			// Another address could belong to another program, which would then get the
			// desk's calls and its one-time pairing code.
			return fmt.Errorf("local_url: must be the address in listen (%s)", c.Listen)
		}
	}
	for _, a := range c.AllowFrom {
		if net.ParseIP(a) == nil {
			return fmt.Errorf("allow_from: %q is not an IP address", a)
		}
	}
	if c.TimeoutSeconds == 0 {
		c.TimeoutSeconds = 60
	}
	if c.Rate.Max == 0 {
		c.Rate.Max = 20
	}
	if c.Rate.WindowSeconds == 0 {
		c.Rate.WindowSeconds = 600
	}
	if c.TimeoutSeconds < 0 || c.Rate.Max < 0 || c.Rate.WindowSeconds < 0 {
		return errors.New("timeout_seconds and rate values must be positive")
	}
	if c.Rate.Max > maxRate || c.Rate.WindowSeconds > maxRateWindow {
		return fmt.Errorf("rate: max must be at most %d and window_seconds at most %d", maxRate, maxRateWindow)
	}
	if c.APNs != nil && (c.APNs.KeyID == "" || c.APNs.TeamID == "" || c.APNs.Topic == "") {
		// The topic is the app's bundle ID. There is no safe default.
		return errors.New("apns: key_id, team_id, and topic must all be set")
	}
	if c.APNs != nil && c.APNs.Sandbox != nil && (c.APNs.Sandbox.KeyFile == "" || c.APNs.Sandbox.KeyID == "") {
		return errors.New("apns.sandbox: key_file and key_id must both be set")
	}
	return nil
}

// nameProblem says why the app refuses the relay's name, or "".
func (c *Config) nameProblem() string {
	// The name rule is the same as for key names.
	if !keyNameRE.MatchString(c.Name) {
		return fmt.Sprintf("name %q: the app accepts only 1 to 32 of a-z, 0-9, and -", c.Name)
	}
	return ""
}

// urlProblem says why the app cannot use the relay's URL, or "".
func (c *Config) urlProblem() string {
	u, err := url.Parse(c.URL)
	switch {
	case err != nil || u.Scheme != "https":
		return fmt.Sprintf("url %q: the app accepts only https", c.URL)
	case (u.Path != "" && u.Path != "/") || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.User != nil:
		return fmt.Sprintf("url %q: it must have no path, query, or user, because the phone signs the path", u.Redacted())
	}
	return ""
}

// Warnings lists the values that load but do not work. They do not stop the
// relay, because an update must not stop a relay that runs today.
func (c *Config) Warnings() []string {
	var out []string
	for _, w := range []string{c.nameProblem(), c.urlProblem()} {
		if w != "" {
			out = append(out, w)
		}
	}
	if c.NtfyURL != "" {
		// Do not show the URL: its topic works like a password.
		if u, err := url.Parse(c.NtfyURL); err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Host == "" {
			out = append(out, "ntfy_url is not an http or https URL, so no alert can be sent")
		}
	}
	return out
}

// pairProblem says why a pairing link would not work, or "". An http URL on
// loopback passes, because the app's own tests pair with one.
func (c *Config) pairProblem() string {
	if p := c.nameProblem(); p != "" {
		return p
	}
	if CheckLocalURL(c.URL) == nil {
		return ""
	}
	return c.urlProblem()
}

// CheckLocalURL accepts only plain HTTP to a literal loopback address with a
// port and no path, such as http://127.0.0.1:7443. The desk app checks the
// same rules before it uses the address.
func CheckLocalURL(s string) error {
	u, err := url.Parse(s)
	if err != nil {
		return err
	}
	if !strings.HasPrefix(s, "http://") || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" ||
		u.Opaque != "" || (u.Path != "" && u.Path != "/") {
		return errors.New("must be http://127.0.0.1:<port> or http://[::1]:<port>")
	}
	if h := u.Hostname(); h != "127.0.0.1" && h != "::1" {
		return errors.New("host must be 127.0.0.1 or [::1]")
	}
	if p, err := strconv.Atoi(u.Port()); err != nil || p < 1 || p > 65535 || strconv.Itoa(p) != u.Port() {
		return errors.New("needs a port from 1 to 65535")
	}
	return nil
}

// localMatchesListen reports whether the relay listens on local's address: the
// same port, and the same host or a wildcard host.
func localMatchesListen(local, listen string) bool {
	u, err := url.Parse(local)
	if err != nil {
		return false
	}
	host, port, err := net.SplitHostPort(listen)
	if err != nil || port != u.Port() {
		return false
	}
	switch host {
	case "", "0.0.0.0":
		return u.Hostname() == "127.0.0.1"
	case "::":
		return true
	}
	return net.ParseIP(host).Equal(net.ParseIP(u.Hostname()))
}
