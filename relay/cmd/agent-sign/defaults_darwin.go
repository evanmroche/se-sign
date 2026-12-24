//go:build darwin

package main

import (
	"os"
	"path/filepath"
)

// Default paths on macOS. The relay runs as the user in a LaunchAgent, so
// everything lives in the user's home. The socket path must stay under 104
// bytes, so it does not go under "Library/Application Support".
func defaultPaths() (config, state, run string) {
	home, err := os.UserHomeDir()
	if err != nil {
		home = "."
	}
	state = filepath.Join(home, ".local", "state", "agent-sign")
	return filepath.Join(home, ".config", "agent-sign", "config.json"), state, filepath.Join(state, "run")
}

// defaultLog is the file that the LaunchAgent sends stderr to (agent-sign.relay.plist).
func defaultLog() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	return filepath.Join(home, "Library", "Logs", "agent-sign.log")
}

// defaultUpdateState is empty: the desk on this Mac installs the relay.
const defaultUpdateState = ""

// defaultAgentMode keeps the agent socket to the user's uid. Agents run as
// that user on the Mac, so no group needs it.
const defaultAgentMode = 0o600
