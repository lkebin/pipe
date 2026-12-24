package main

import (
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	"github.com/coder/websocket"
)

type config struct {
	Token string `json:"token"`
}

func readConfig(path string) (config, bool) {
	data, err := os.ReadFile(path)
	if err != nil {
		return config{}, false
	}
	var c config
	if json.Unmarshal(data, &c) == nil && c.Token != "" {
		return c, true
	}
	return config{}, false
}

func writeConfig(path string, c config) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, _ := json.MarshalIndent(c, "", "  ")
	return os.WriteFile(path, data, 0o600)
}

func loadOrCreateConfig() config {
	path := configPath()
	if c, ok := readConfig(path); ok {
		return c
	}
	// Migrate the legacy ~/.pipe-bridge/config.json if present.
	if legacy := legacyConfigPath(); legacy != path {
		if c, ok := readConfig(legacy); ok {
			if err := writeConfig(path, c); err == nil {
				os.Remove(legacy)
				log.Printf("migrated config %s -> %s", legacy, path)
			} else {
				log.Printf("migrate config failed (%v); using legacy %s", err, legacy)
			}
			return c
		}
	}
	buf := make([]byte, 24)
	rand.Read(buf)
	c := config{Token: hex.EncodeToString(buf)}
	if err := writeConfig(path, c); err != nil {
		log.Fatalf("write config %s: %v", path, err)
	}
	log.Printf("generated new token, stored at %s", path)
	return c
}

func main() {
	listen := flag.String("listen", "127.0.0.1:7473", "listen address")
	verbose := flag.Bool("v", false, "verbose logging (log every client connect/disconnect)")
	tlsCertFile := flag.String("tls-cert", "", "TLS certificate file (requires -tls-key); omit for a random self-signed cert")
	tlsKeyFile := flag.String("tls-key", "", "TLS private key file (requires -tls-cert)")
	flag.Parse()
	verboseLog = *verbose

	cfg := loadOrCreateConfig()
	hub := newHub(cfg.Token)

	tlsCert, fromFiles, err := resolveTLSCert(*tlsCertFile, *tlsKeyFile)
	if err != nil {
		log.Fatal(err)
	}
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{tlsCert},
		MinVersion:   tls.VersionTLS12,
	}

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

	// Advertise on the LAN via Bonjour when listening on a reachable address.
	stopBonjour := func() {}
	if host, portStr, err := net.SplitHostPort(*listen); err == nil && host != "127.0.0.1" && host != "localhost" && host != "::1" {
		port, _ := strconv.Atoi(portStr)
		hostname, _ := os.Hostname()
		if hostname == "" {
			hostname = "pipe-bridge"
		}
		stopBonjour = startBonjour("pipe-bridge on "+hostname, port)
	}

	// Kill the dns-sd child cleanly on SIGINT/SIGTERM.
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-sigCh
		stopBonjour()
		os.Exit(0)
	}()

	ln, err := tls.Listen("tcp", *listen, tlsCfg)
	if err != nil {
		log.Fatal(err)
	}
	certMode := "random self-signed"
	if fromFiles {
		certMode = "file " + *tlsCertFile
	}
	log.Printf("pipe-bridge listening on %s (wss, cert: %s; token in %s)", *listen, certMode, configPath())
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
	if err := http.Serve(ln, nil); err != nil {
		log.Fatal(err)
	}
}
