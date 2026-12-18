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
		if server, err := zeroconf.Register("pipe-bridge on "+hostname, "_pipe-bridge._tcp", "local.", port, []string{"proto=1"}, nil); err == nil {
			defer server.Shutdown()
			log.Printf("Bonjour: advertising _pipe-bridge._tcp on port %d", port)
		} else {
			log.Printf("Bonjour advertise failed: %v", err)
		}
	}

	log.Printf("pipe-bridge listening on %s (web UI at http://%s/, token in ~/.pipe-bridge/config.json)", *listen, *listen)
	if err := http.ListenAndServe(*listen, nil); err != nil {
		log.Fatal(err)
	}
}