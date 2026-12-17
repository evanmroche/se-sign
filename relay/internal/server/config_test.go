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
