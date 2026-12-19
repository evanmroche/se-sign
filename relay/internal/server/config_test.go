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
	c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "ABC123DEFG", TeamID: "ABCDE12345", Topic: "com.example.sesign"}
	if err := c.Check(); err != nil {
		t.Fatalf("full apns: %v", err)
	}
	for _, f := range []func(*APNsConfig){
		func(a *APNsConfig) { a.KeyID = "" },
		func(a *APNsConfig) { a.TeamID = "" },
		func(a *APNsConfig) { a.Topic = "" },
	} {
		c = base()
		c.APNs = &APNsConfig{KeyFile: "apns.p8", KeyID: "ABC123DEFG", TeamID: "ABCDE12345", Topic: "com.example.sesign"}
		f(c.APNs)
		if err := c.Check(); err == nil {
			t.Fatalf("accepted %+v", *c.APNs)
		}
	}
}

func TestConfigLocalURL(t *testing.T) {
	for _, ok := range []string{"", "http://127.0.0.1:7443", "http://127.0.0.1:7443/", "http://[::1]:7443"} {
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
	} {
		c := Config{Name: "mac", URL: "https://mac.example.ts.net:8443", Listen: "127.0.0.1:7443", LocalURL: bad}
		if err := c.Check(); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}
