//go:build !darwin

package main

// Default paths on Linux. systemd makes the state and runtime directories
// (StateDirectory= and RuntimeDirectory= in se-sign.service).
func defaultPaths() (config, state, run string) {
	return "/etc/se-sign/config.json", "/var/lib/se-sign", "/run/se-sign"
}

// defaultAgentMode lets the se-sign group reach the agent socket.
const defaultAgentMode = 0o660
