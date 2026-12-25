package main

import (
	"crypto/rand"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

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
				logger.Info("config migrated", "component", "config", "from", legacy, "to", path)
			} else {
				logger.Warn("config migrate failed; using legacy", "component", "config", "err", err, "legacy", legacy)
			}
			return c
		}
	}
	if _, err := os.Stat(path); err == nil {
		logger.Warn("config unreadable or empty; generating a new token (clients must re-pair)",
			"component", "config", "path", path)
	}
	buf := make([]byte, 24)
	if _, err := rand.Read(buf); err != nil {
		fatal("generate token failed", "component", "config", "err", err)
	}
	c := config{Token: hex.EncodeToString(buf)}
	if err := writeConfig(path, c); err != nil {
		fatal("write config failed", "component", "config", "path", path, "err", err)
	}
	logger.Info("generated new token", "component", "config", "path", path)
	return c
}

func main() {
	listen := flag.String("listen", "127.0.0.1:7473", "listen address")
	verbose := flag.Bool("v", false, "alias for -log-level debug")
	logLevel := flag.String("log-level", "info", "log level: debug|info|warn|error")
	logFormat := flag.String("log-format", "text", "log format: text|json")
	tlsCertFile := flag.String("tls-cert", "", "TLS certificate file (requires -tls-key); omit for a random self-signed cert")
	tlsKeyFile := flag.String("tls-key", "", "TLS private key file (requires -tls-cert)")
	piBin := flag.String("pi", "", "path to the pi binary for new sessions (default: auto-detect)")
	tmuxBin := flag.String("tmux", "", "path to the tmux binary for new sessions (default: auto-detect)")
	flag.Parse()
	if *verbose {
		*logLevel = "debug"
	}
	l, err := newLogger(*logLevel, *logFormat, os.Stderr)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	logger = l
	piBinOverride = *piBin
	tmuxBinOverride = *tmuxBin

	cfg := loadOrCreateConfig()
	hub := newHub(cfg.Token)

	tlsCert, fromFiles, err := resolveTLSCert(*tlsCertFile, *tlsKeyFile)
	if err != nil {
		fatal("resolve TLS cert failed", "component", "tls", "err", err)
	}
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{tlsCert},
		MinVersion:   tls.VersionTLS12,
	}

	connSlots := make(chan struct{}, 256)
	mux := http.NewServeMux()
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		select {
		case connSlots <- struct{}{}:
			defer func() { <-connSlots }()
		default:
			http.Error(w, "too many connections", http.StatusServiceUnavailable)
			return
		}
		// Default same-origin check applies when an Origin header is present;
		// the iOS app and pi extension send none.
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{})
		if err != nil {
			logger.Warn("ws accept failed", "component", "conn", "remote", r.RemoteAddr, "err", err)
			return
		}
		c := newConn(ws, hub, r.RemoteAddr)
		logger.Debug("ws accepted", "component", "conn", "remote", c.remote)
		c.readPump()
	})

	ln, err := tls.Listen("tcp", *listen, tlsCfg)
	if err != nil {
		fatal("listen failed", "component", "main", "listen", *listen, "err", err)
	}

	// Advertise on the LAN via Bonjour when listening on a reachable address.
	// Started only after the listener is up so early errors can't orphan dns-sd.
	stopBonjour := func() {}
	if host, portStr, err := net.SplitHostPort(*listen); err == nil && host != "127.0.0.1" && host != "localhost" && host != "::1" {
		port, _ := strconv.Atoi(portStr)
		hostname, _ := os.Hostname()
		if hostname == "" {
			hostname = "pipe-bridge"
		}
		stopBonjour = startBonjour("pipe-bridge on "+hostname, port)
	}
	// Stop the dns-sd child cleanly on SIGINT/SIGTERM/SIGHUP.
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	go func() {
		<-sigCh
		stopBonjour()
		os.Exit(0)
	}()

	certMode := "random self-signed"
	if fromFiles {
		certMode = "file " + *tlsCertFile
	}
	logger.Info("bridge listening", "component", "main", "listen", *listen, "cert", certMode, "config", configPath())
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
				logger.Info("reachable IPv4 addresses", "component", "main", "ips", strings.Join(ips, ","), "port", portStr)
			}
		}
	}
	srv := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	if err := srv.Serve(ln); err != nil {
		stopBonjour()
		fatal("serve failed", "component", "main", "err", err)
	}
}
