package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestConfigDirRespectsXDG(t *testing.T) {
	t.Setenv("HOME", "/tmp/home-test")
	t.Setenv("XDG_CONFIG_HOME", "/tmp/xdg-test")
	if got, want := configPath(), "/tmp/xdg-test/pipe/bridge.json"; got != want {
		t.Errorf("configPath = %q, want %q", got, want)
	}
	t.Setenv("XDG_CONFIG_HOME", "")
	if got, want := configPath(), "/tmp/home-test/.config/pipe/bridge.json"; got != want {
		t.Errorf("fallback configPath = %q, want %q", got, want)
	}
}

func TestLoadOrCreateConfigCreatesNew(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	c := loadOrCreateConfig()
	if len(c.Token) != 48 {
		t.Fatalf("token len = %d, want 48", len(c.Token))
	}
	fi, err := os.Stat(configPath())
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("perm = %v, want 0600", fi.Mode().Perm())
	}
	if again := loadOrCreateConfig(); again.Token != c.Token {
		t.Errorf("token changed on second load")
	}
}

func TestLoadOrCreateConfigMigratesLegacy(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "")
	legacy := filepath.Join(home, ".pipe-bridge", "config.json")
	if err := os.MkdirAll(filepath.Dir(legacy), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(legacy, []byte(`{"token":"legacy-token-abc"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	c := loadOrCreateConfig()
	if c.Token != "legacy-token-abc" {
		t.Fatalf("token = %q, want legacy token", c.Token)
	}
	if _, ok := readConfig(configPath()); !ok {
		t.Errorf("new config not written at %s", configPath())
	}
	if _, err := os.Stat(legacy); !os.IsNotExist(err) {
		t.Errorf("legacy config still present (err=%v)", err)
	}
}
