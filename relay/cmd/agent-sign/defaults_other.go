//go:build !darwin

package main

// Default paths on Linux. systemd makes the state and runtime directories
// (StateDirectory= and RuntimeDirectory= in agent-sign.service).
func defaultPaths() (config, state, run string) {
	return "/etc/agent-sign/config.json", "/var/lib/agent-sign", "/run/agent-sign"
}

// defaultLog is empty: the journal keeps the log, and limits its size.
func defaultLog() string { return "" }

// defaultUpdateState is the file that agent-sign-update writes as root.
const defaultUpdateState = "/run/agent-sign-update/status.json"

// defaultAgentMode lets the agent-sign group reach the agent socket.
const defaultAgentMode = 0o660
