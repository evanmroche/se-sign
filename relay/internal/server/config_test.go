package server

import "testing"

func TestConfigAPNsNeedsEveryField(t *testing.T) {
	base := func() Config {
		return Config{Name: "build-vm", URL: "https://signer.example.com", Listen: "127.0.0.1:7443"}
	}
	c := base()
	if err := c.Check(); err != nil {
		t.Fatalf("no apns: %v", err)
	}
	c = base()
	c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "ABC123DEFG", TeamID: "ABCDE12345", Topic: "com.example.agentsign"}
	if err := c.Check(); err != nil {
		t.Fatalf("full apns: %v", err)
	}
	for _, f := range []func(*APNsConfig){
		func(a *APNsConfig) { a.KeyID = "" },
		func(a *APNsConfig) { a.TeamID = "" },
		func(a *APNsConfig) { a.Topic = "" },
	} {
		c = base()
		c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "ABC123DEFG", TeamID: "ABCDE12345", Topic: "com.example.agentsign"}
		f(c.APNs)
		if err := c.Check(); err == nil {
			t.Fatalf("accepted %+v", *c.APNs)
		}
	}
	for k, ok := range map[APNsKey]bool{{"s.p8", "SANDBOX123"}: true, {"", "SANDBOX123"}: false, {"s.p8", ""}: false} {
		c = base()
		c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "ABC123DEFG", TeamID: "ABCDE12345", Topic: "com.example.agentsign", Sandbox: &k}
		if err := c.Check(); (err == nil) != ok {
			t.Errorf("sandbox %+v: %v", k, err)
		}
	}
}

func TestConfigLocalURL(t *testing.T) {
	for _, ok := range []string{"", "http://127.0.0.1:7443", "http://127.0.0.1:7443/"} {
		c := Config{Name: "mac", URL: "https://mac.example.ts.net:8443", Listen: "127.0.0.1:7443", LocalURL: ok}
		if err := c.Check(); err != nil {
			t.Errorf("refused %q: %v", ok, err)
		}
	}
	for _, bad := range []string{
		"https://127.0.0.1:7443",     // the relay serves plain HTTP
		"http://localhost:7443",      // a name can resolve elsewhere
		"http://10.0.0.5:7443",       // not loopback
		"http://127.0.0.1",           // no port
		"http://127.0.0.1:0",         // no real port
		"http://127.0.0.1:7443/x",    // a path changes the signed path
		"http://127.0.0.1:7443/?a=b", // a query
		"http://u:p@127.0.0.1:7443",  // user info
		"127.0.0.1:7443",             // no scheme
		"http://127.0.0.1:7443?",     // an empty query
		"HTTP://127.0.0.1:7443",      // the desk accepts only lowercase http
		"http://127.0.0.1:99999",     // no such port
		"http://127.0.0.1:07443",     // not the canonical port
		"http://[::1]:7443",          // the relay listens on 127.0.0.1 only
		"http://127.0.0.1:7444",      // another port
	} {
		c := Config{Name: "mac", URL: "https://mac.example.ts.net:8443", Listen: "127.0.0.1:7443", LocalURL: bad}
		if err := c.Check(); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestConfigLocalURLWildcardListen(t *testing.T) {
	for listen, local := range map[string]string{
		"0.0.0.0:7443": "http://127.0.0.1:7443",
		"[::]:7443":    "http://[::1]:7443",
		"[::1]:7443":   "http://[::1]:7443",
	} {
		c := Config{Name: "mac", URL: "https://mac.example.ts.net:8443", Listen: listen, LocalURL: local}
		if err := c.Check(); err != nil {
			t.Errorf("listen %s, local %s: %v", listen, local, err)
		}
	}
	c := Config{Name: "mac", URL: "https://mac.example.ts.net:8443", Listen: "0.0.0.0:7443", LocalURL: "http://[::1]:7443"}
	if err := c.Check(); err == nil {
		t.Error("accepted [::1] for an IPv4 wildcard listen")
	}
}
