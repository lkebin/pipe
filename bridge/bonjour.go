package main

import (
	"os/exec"
	"runtime"
	"strconv"
	"sync"
	"time"
)

// cmdAdvertiser is an external mDNS registrar binary with its argument layout.
type cmdAdvertiser struct {
	bin  string
	argv func(instance string, port int) []string
}

// commandAdvertisers lists the system mDNS registrar per OS. Platforms with no
// known registrar return nil (discovery is then disabled).
func commandAdvertisers(goos string) []cmdAdvertiser {
	switch goos {
	case "darwin", "windows":
		// macOS ships dns-sd; Windows has it with Bonjour Print Services.
		return []cmdAdvertiser{{
			bin: "dns-sd",
			argv: func(instance string, port int) []string {
				return []string{"-R", instance, "_pipe-bridge._tcp", "local.", strconv.Itoa(port), "proto=1"}
			},
		}}
	case "linux":
		// avahi-utils: avahi-publish-service <name> <type> <port> [<txt>...]
		return []cmdAdvertiser{{
			bin: "avahi-publish-service",
			argv: func(instance string, port int) []string {
				return []string{instance, "_pipe-bridge._tcp", strconv.Itoa(port), "proto=1"}
			},
		}}
	}
	return nil
}

// startCommandAdvertiser supervises an external registrar binary, restarting
// it if it exits, and guarantees the child is gone by the time stop() returns.
func startCommandAdvertiser(path string, args []string, port int, via string) (stop func()) {
	var stopOnce sync.Once
	done := make(chan struct{})
	var mu sync.Mutex
	var proc *exec.Cmd
	stopped := false
	announced := false
	var wg sync.WaitGroup
	wg.Add(1)

	go func() {
		defer wg.Done()
		for {
			// Checking `stopped` and starting the child under the same lock
			// guarantees stop() never misses a process that is being spawned.
			mu.Lock()
			if stopped {
				mu.Unlock()
				return
			}
			cmd := exec.Command(path, args...)
			if err := cmd.Start(); err != nil {
				mu.Unlock()
				logger.Warn("bonjour external registrar failed to start", "component", "bonjour", "via", via, "err", err)
				return
			}
			proc = cmd
			mu.Unlock()
			if !announced {
				announced = true
				logger.Info("bonjour advertising", "component", "bonjour",
					"service", "_pipe-bridge._tcp", "port", port, "via", via)
			}
			_ = cmd.Wait() // blocks until killed or exited
			mu.Lock()
			proc = nil
			mu.Unlock()
			select {
			case <-done:
				return
			case <-time.After(2 * time.Second):
			}
		}
	}()

	return func() {
		stopOnce.Do(func() {
			mu.Lock()
			stopped = true
			if proc != nil && proc.Process != nil {
				_ = proc.Process.Kill()
			}
			mu.Unlock()
			close(done)
			// Wait for the supervisor goroutine to finish so no child can be
			// started (or left behind) after stop() returns.
			wg.Wait()
		})
	}
}

// startBonjour advertises the bridge on the LAN using the OS-provided mDNS
// registrar: dns-sd on macOS/Windows (Bonjour), avahi-publish-service on Linux
// (avahi-utils). These register with the system daemon, which announces on
// every active interface (en0, VPN utun's, …) and stays reliable across
// sleep/wake and network changes. There is no in-process fallback: when no
// registrar binary is installed, discovery is simply disabled (manual
// host:port entry in the app still works).
func startBonjour(instance string, port int) (stop func()) {
	for _, adv := range commandAdvertisers(runtime.GOOS) {
		if path, err := exec.LookPath(adv.bin); err == nil {
			return startCommandAdvertiser(path, adv.argv(instance, port), port, adv.bin)
		}
	}
	hint := "install Bonjour"
	if runtime.GOOS == "linux" {
		hint = "install avahi-utils"
	} else if runtime.GOOS == "darwin" {
		hint = "dns-sd should ship with macOS"
	}
	logger.Warn("bonjour discovery disabled: no system mDNS registrar found",
		"component", "bonjour", "os", runtime.GOOS, "hint", hint)
	return func() {}
}
