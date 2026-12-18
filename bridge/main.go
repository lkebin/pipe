package main

import (
	"crypto/rand"
	"embed"
	"encoding/hex"
	"encoding/json"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/coder/websocket"
	"github.com/grandcat/zeroconf"
)

//go:embed web/index.html
var webFS embed.FS

type config struct {
	Token string `json:"token"`
}

func loadOrCreateConfig() config {
	home, _ := os.UserHomeDir()
	dir := filepath.Join(home, ".pipe-bridge")
	path := filepath.Join(dir, "config.json")
	if data, err := os.ReadFile(path); err == nil {
		var c config
		if json.Unmarshal(data, &c) == nil && c.Token != "" {
			return c
		}
	}
	buf := make([]byte, 24)
	rand.Read(buf)
	c := config{Token: hex.EncodeToString(buf)}
	os.MkdirAll(dir, 0o700)
	data, _ := json.MarshalIndent(c, "", "  ")
	os.WriteFile(path, data, 0o600)
	log.Printf("generated new token, stored at %s", path)
	return c
}

func main() {
	listen := flag.String("listen", "127.0.0.1:7777", "listen address")
	flag.Parse()

	cfg := loadOrCreateConfig()
	hub := newHub(cfg.Token)

	http.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			InsecureSkipVerify: true, // allow any origin (local tool)
		})
		if err != nil {
			log.Printf("accept: %v", err)
			return
		}
		c := newConn(ws, hub)
		c.readPump()
	})

	// Web client (single-page, served from the embedded index.html).
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		data, _ := webFS.ReadFile("web/index.html")
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(data)
	})

	// Advertise on the LAN via Bonjour when listening on a reachable address.
	if host, portStr, err := net.SplitHostPort(*listen); err == nil && host != "127.0.0.1" && host != "localhost" && host != "::1" {
		port, _ := strconv.Atoi(portStr)
		hostname, _ := os.Hostname()
		if hostname == "" {
			hostname = "pipe-bridge"
		}
		instance := "pipe-bridge on " + hostname
		advertise := func() (*zeroconf.Server, error) {
			return zeroconf.Register(instance, "_pipe-bridge._tcp", "local.", port, []string{"proto=1"}, nil)
		}
		server, err := advertise()
		if err != nil {
			log.Printf("Bonjour advertise failed: %v", err)
		} else {
			log.Printf("Bonjour: advertising _pipe-bridge._tcp on port %d", port)
			// Re-register periodically: registrations can silently die across
			// sleep/wake or network changes, leaving the bridge undiscoverable.
			// mDNS traffic is a few UDP packets per cycle — negligible cost.
			go func() {
				for range time.Tick(15 * time.Second) {
					server.Shutdown()
					ns, e := advertise()
					if e != nil {
						log.Printf("Bonjour re-advertise failed: %v", e)
						continue
					}
					server = ns
				}
			}()
		}
	}

	log.Printf("pipe-bridge listening on %s (web UI at http://%s/, token in ~/.pipe-bridge/config.json)", *listen, *listen)
	// Print reachable IPv4 addresses (LAN / VPN) so it's obvious what to enter
	// in the app when Bonjour doesn't work (e.g. over a VPN).
	if _, portStr, err := net.SplitHostPort(*listen); err == nil {
		if addrs, err := net.InterfaceAddrs(); err == nil {
			var ips []string
			for _, a := range addrs {
				if ipn, ok := a.(*net.IPNet); ok && !ipn.IP.IsLoopback() {
					if v4 := ipn.IP.To4(); v4 != nil {
						ips = append(ips, v4.String())
					}
				}
			}
			if len(ips) > 0 {
				log.Printf("reachable at (IPv4): %s — connect with host=<one of these> port=%s", strings.Join(ips, ", "), portStr)
			}
		}
	}
	if err := http.ListenAndServe(*listen, nil); err != nil {
		log.Fatal(err)
	}
}