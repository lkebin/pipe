package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// TestStartBonjourStopKillsChild exercises the start/stop race repeatedly:
// after stop() returns, the fake dns-sd child must be gone and no new one may
// have been spawned.
func TestStartBonjourStopKillsChild(t *testing.T) {
	dir := t.TempDir()
	pidFile := filepath.Join(dir, "pid")
	// Fake dns-sd: record its PID then block until killed.
	script := "#!/bin/sh\necho $$ > " + pidFile + "\nexec sleep 60\n"
	if err := os.WriteFile(filepath.Join(dir, "dns-sd"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))

	for i := 0; i < 20; i++ {
		os.Remove(pidFile)
		stop := startBonjour("pipe-bridge test", 7473)
		// Wait for the child to start (or stop immediately on odd iterations to
		// hit the spawn/shutdown race).
		if i%2 == 0 {
			deadline := time.Now().Add(2 * time.Second)
			for {
				if _, err := os.Stat(pidFile); err == nil {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("iter %d: fake dns-sd never started", i)
				}
				time.Sleep(5 * time.Millisecond)
			}
		}
		stop()
		raw, err := os.ReadFile(pidFile)
		if err != nil {
			continue // stopped before the child spawned: nothing to leak
		}
		pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
		if err != nil {
			t.Fatalf("iter %d: bad pid file: %v", i, err)
		}
		// Give the kill a moment; the child must not be alive after stop().
		deadline := time.Now().Add(2 * time.Second)
		for {
			err := syscall.Kill(pid, 0)
			if err != nil {
				break // ESRCH: gone
			}
			if time.Now().After(deadline) {
				t.Fatalf("iter %d: fake dns-sd pid %d still alive after stop()", i, pid)
			}
			time.Sleep(5 * time.Millisecond)
		}
	}
}
