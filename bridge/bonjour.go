package main

import (
	"log"
	"os/exec"
	"strconv"
	"sync"
	"time"

	"github.com/grandcat/zeroconf"
)

// startBonjour advertises the bridge on the LAN.
//
// Prefers the macOS-native `dns-sd -R` command: it registers with the system
// mDNSResponder, which announces on every active interface (en0, VPN utun's,
// …) and stays reliable across sleep/wake and network changes. The pure-Go
// zeroconf responder is used as a fallback when `dns-sd` is unavailable; it
// was observed to silently stop announcing on non-loopback interfaces after
// running for a while.
func startBonjour(instance string, port int) (stop func()) {
	var stopOnce sync.Once
	if path, err := exec.LookPath("dns-sd"); err == nil {
		done := make(chan struct{})
		var mu sync.Mutex
		var proc *exec.Cmd
		announced := false

		go func() {
			for {
				select {
				case <-done:
					return
				default:
				}
				cmd := exec.Command(path, "-R", instance, "_pipe-bridge._tcp", "local.", strconv.Itoa(port), "proto=1")
				if err := cmd.Start(); err != nil {
					log.Printf("Bonjour: dns-sd failed to start: %v", err)
					return
				}
				mu.Lock()
				proc = cmd
				mu.Unlock()
				if !announced {
					announced = true
					log.Printf("Bonjour: advertising _pipe-bridge._tcp on port %d (dns-sd)", port)
				}
				_ = cmd.Wait() // blocks until killed or exited
				select {
				case <-done:
					return
				case <-time.After(2 * time.Second):
				}
			}
		}()

		return func() {
			stopOnce.Do(func() {
				close(done)
				mu.Lock()
				if proc != nil && proc.Process != nil {
					_ = proc.Process.Kill()
				}
				mu.Unlock()
			})
		}
	}

	// Fallback: pure-Go mDNS responder, re-announced periodically.
	advertise := func() (*zeroconf.Server, error) {
		return zeroconf.Register(instance, "_pipe-bridge._tcp", "local.", port, []string{"proto=1"}, nil)
	}
	server, err := advertise()
	if err != nil {
		log.Printf("Bonjour advertise failed: %v", err)
		return func() {}
	}
	log.Printf("Bonjour: advertising _pipe-bridge._tcp on port %d (zeroconf)", port)
	bonjourDone := make(chan struct{})
	go func() {
		for {
			select {
			case <-bonjourDone:
				return
			case <-time.After(15 * time.Second):
				server.Shutdown()
				if ns, e := advertise(); e == nil {
					server = ns
				} else {
					log.Printf("Bonjour re-advertise failed: %v", e)
				}
			}
		}
	}()
	return func() {
		stopOnce.Do(func() {
			close(bonjourDone)
			server.Shutdown()
		})
	}
}