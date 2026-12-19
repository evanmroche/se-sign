package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
)

// Config is /etc/se-sign/config.json. It holds no secrets.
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
	if err := c.Check(); err != nil {
		return Config{}, fmt.Errorf("config %s: %w", path, err)
	}
	return c, nil
}

// Check fills in defaults and refuses a config that cannot work.
func (c *Config) Check() error {
	if c.Name == "" {
		return errors.New("name is empty")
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
	if c.APNs != nil && (c.APNs.KeyID == "" || c.APNs.TeamID == "" || c.APNs.Topic == "") {
		// The topic is the app's bundle ID. There is no safe default.
		return errors.New("apns: key_id, team_id, and topic must all be set")
	}
	return nil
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
