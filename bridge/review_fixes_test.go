package main

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// Regression: two invalid-token frames used to panic the bridge (send on
// closed channel). The server must stay alive and serve new clients.
func TestInvalidTokenFloodKeepsBridgeAlive(t *testing.T) {
	env := newTestEnv(t)
	c := env.dial(t, nil)
	c.send(map[string]any{"type": "hello", "role": "client", "token": "bad"})
	c.send(map[string]any{"type": "hello", "role": "client", "token": "bad"})
	time.Sleep(150 * time.Millisecond)

	cl := env.dialClient(t)
	cl.send(map[string]any{"type": "list_sessions"})
	m := cl.expect("sessions")
	if m["type"] != "sessions" {
		t.Fatalf("unexpected reply: %v", m)
	}
}

func TestMalformedFrameClosesConnection(t *testing.T) {
	env := newTestEnv(t)
	c := env.dial(t, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := c.c.Write(ctx, websocket.MessageText, []byte("not-json")); err != nil {
		t.Fatalf("write: %v", err)
	}
	select {
	case _, ok := <-c.inbox:
		if ok {
			// A valid message could only be an error reply; wait for close.
			for range c.inbox {
			}
		}
	case <-time.After(3 * time.Second):
		t.Fatal("connection was not closed after malformed frame")
	}
}

func TestAuthTimeoutClosesUnauthenticatedConn(t *testing.T) {
	env := newTestEnv(t)
	env.hub.authTimeout = 150 * time.Millisecond
	c := env.dial(t, nil)
	select {
	case _, ok := <-c.inbox:
		if ok {
			t.Fatal("unexpected message from idle unauthenticated conn")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("unauthenticated connection was not closed after authTimeout")
	}
}

func TestReRegisterCleansOldSession(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	ext.send(map[string]any{
		"type":    "register",
		"session": map[string]any{"id": "s2", "cwd": "/tmp/p2"},
		"status":  "idle",
	})

	cl := env.dialClient(t)
	cl.send(map[string]any{"type": "list_sessions"})
	m := cl.expect("sessions")
	sessions, _ := m["sessions"].([]any)
	if len(sessions) != 1 {
		t.Fatalf("sessions = %v, want only s2", m["sessions"])
	}
	only, _ := sessions[0].(map[string]any)
	if only["id"] != "s2" {
		t.Fatalf("session = %v, want s2", only)
	}

	// Requesting history for the stale id must fail cleanly, not panic.
	cl.send(map[string]any{"type": "get_history", "sessionID": "s1", "reqId": "q1"})
	e := cl.expect("error")
	if e["error"] != "session offline" {
		t.Fatalf("error = %v, want session offline", e)
	}
}

func TestHomeUnsetFailsClosed(t *testing.T) {
	t.Setenv("HOME", "")
	if _, _, _, err := listDirs(""); err == nil {
		t.Error("listDirs(\"\") should error when HOME is unset")
	}
	if _, err := makeSessionDir("", "x"); err == nil {
		t.Error("makeSessionDir should error when HOME is unset")
	}
	if _, err := createSession("", ""); err == nil {
		t.Error("createSession should error when HOME is unset")
	}
}

func TestConfigIgnoresRelativeXDG(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "relative/xdg")
	want := filepath.Join(home, ".config", "pipe", "bridge.json")
	if got := configPath(); got != want {
		t.Errorf("configPath = %q, want %q (relative XDG ignored)", got, want)
	}
}

func TestCorruptConfigRegeneratesToken(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "")
	path := configPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("{not valid json"), 0o600); err != nil {
		t.Fatal(err)
	}
	c := loadOrCreateConfig()
	if len(c.Token) != 48 {
		t.Fatalf("token len = %d, want 48", len(c.Token))
	}
	if got, ok := readConfig(path); !ok || got.Token != c.Token {
		t.Errorf("new token not persisted: ok=%v", ok)
	}
}
