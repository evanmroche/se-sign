package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/pem"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/evanmroche/agent-sign/relay/internal/apns"
	"github.com/evanmroche/agent-sign/relay/internal/server"
)

func TestNewPusher(t *testing.T) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		t.Fatal(err)
	}
	good, bad := filepath.Join(t.TempDir(), "apns.p8"), "/no/such/key"
	if err := os.WriteFile(good, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct {
		main, sandbox string // key files. No sandbox: one key
		prod, dev     string // the key ID for each environment, or ""
		problem       string // how the text for health starts
	}{
		"one key":             {good, "", "MAIN", "MAIN", ""},
		"two keys":            {good, good, "MAIN", "SANDBOX", ""},
		"no key":              {bad, "", "", "", "push is off: cannot load the APNs key: "},
		"no sandbox key":      {good, bad, "MAIN", "", "push is off for builds from Xcode: "},
		"only a sandbox key":  {bad, good, "", "SANDBOX", "push is off for builds from TestFlight and the App Store: "},
		"neither of two keys": {bad, bad, "", "", "push is off for builds from TestFlight and the App Store: "},
	} {
		cfg := server.APNsConfig{KeyFile: c.main, KeyID: "MAIN", TeamID: "T", Topic: "com.example.agentsign"}
		if c.sandbox != "" {
			cfg.Sandbox = &server.APNsKey{KeyFile: c.sandbox, KeyID: "SANDBOX"}
		}
		p, problem := newPusher(cfg, log.New(io.Discard, "", 0))
		if (c.problem == "") != (problem == "") || !strings.HasPrefix(problem, c.problem) {
			t.Errorf("%s: %q", name, problem)
		}
		if p == nil {
			if c.prod+c.dev != "" {
				t.Errorf("%s: no pusher", name)
			}
			continue
		}
		id := func(c *apns.Client) string {
			if c == nil {
				return ""
			}
			return c.KeyID
		}
		if e := p.(apns.ByEnv); id(e.Production) != c.prod || id(e.Development) != c.dev || (c.sandbox == "" && e.Production != e.Development) {
			t.Errorf("%s: %+v", name, e)
		}
	}
}
