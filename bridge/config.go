package main

import (
	"os"
	"path/filepath"
)

// configDir returns the per-user config/log directory:
// $XDG_CONFIG_HOME/pipe, or ~/.config/pipe when XDG_CONFIG_HOME is unset/empty.
func configDir() string {
	base := os.Getenv("XDG_CONFIG_HOME")
	if base == "" || !filepath.IsAbs(base) {
		// XDG spec: relative paths in XDG_CONFIG_HOME must be ignored.
		home, _ := os.UserHomeDir()
		base = filepath.Join(home, ".config")
	}
	return filepath.Join(base, "pipe")
}

// configPath returns the bridge config file path ($XDG_CONFIG_HOME/pipe/bridge.json).
func configPath() string {
	return filepath.Join(configDir(), "bridge.json")
}

// legacyConfigPath returns the pre-XDG config path (~/.pipe-bridge/config.json).
func legacyConfigPath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".pipe-bridge", "config.json")
}
