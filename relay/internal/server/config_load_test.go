package server

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadConfig(t *testing.T) {
	load := func(body string) error {
		p := filepath.Join(t.TempDir(), "config.json")
		os.WriteFile(p, []byte(body), 0o600)
		_, err := LoadConfig(p)
		return err
	}
	base := `{"name":"vm","url":"https://s.example.com","listen":"127.0.0.1:1"%s}%s`
	for _, ok := range []string{"", `,"timeout_seconds":10`, `,"timeout_seconds":70`, `,"timeout_seconds":0`, `,"rate":{"max":20,"window_seconds":600}`,
		// The config of the release before, and the one with two keys.
		`,"apns":{"key_file":"a.p8","key_id":"K","team_id":"T","topic":"com.example.agentsign"}`,
		`,"apns":{"key_file":"a.p8","key_id":"K","team_id":"T","topic":"com.example.agentsign","sandbox":{"key_file":"s.p8","key_id":"S"}}`} {
		if err := load(fmt.Sprintf(base, ok, "\n")); err != nil {
			t.Errorf("%s: %v", ok, err)
		}
	}
	for _, bad := range []string{`,"timeout_seconds":9`, `,"timeout_seconds":71`, `,"timeout_seconds":-1`, `,"timeout_seconds":9300000000`,
		`,"rate":{"max":20,"window_seconds":9300000000}`, `,"rate":{"max":9300000000}`, `,"timeout":60`,
		// A relay does not start with a field from a later release, in the apns block too. So the owner
		// takes such a field out before a rollback.
		`,"apns":{"key_file":"a.p8","key_id":"K","team_id":"T","topic":"com.example.agentsign","later":{}}`,
		`,"apns":{"key_file":"a.p8","key_id":"K","team_id":"T","topic":"com.example.agentsign","sandbox":{"key_file":"s.p8","key_id":"S","topic":"x"}}`} {
		if err := load(fmt.Sprintf(base, bad, "")); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
	if err := load(fmt.Sprintf(base, `,"timeout_seconds":180`, "")); err == nil || !strings.Contains(err.Error(), "timeout_seconds is 180. It must be from 10 to 70") {
		t.Errorf("timeout text: %v", err)
	}
	for _, tail := range []string{"{}", "x", "]"} {
		if err := load(fmt.Sprintf(base, "", tail)); err == nil {
			t.Errorf("accepted %q after the object", tail)
		}
	}
	if err := load(`{"name":"a\nb","url":"https://s.example.com","listen":"127.0.0.1:1"}`); err == nil {
		t.Error("accepted a line break in the name")
	}
	for _, f := range []string{"../../deploy/config.example.json", "../../deploy/macos/config.example.json", "../../../e2e/config.json"} {
		c, err := LoadConfig(f)
		if err != nil || (len(c.Warnings()) != 0 && !strings.Contains(f, "macos")) {
			t.Errorf("%s: %v %q", f, err, c.Warnings())
		}
	}
}
