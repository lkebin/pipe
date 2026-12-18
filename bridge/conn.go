package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// verboseLog logs every connection close (including normal client disconnects).
// Off by default: only anomalies (ping timeouts, write errors, unexpected
// read errors) are logged.
var verboseLog = false

// isExpectedClose reports whether err is a routine disconnect (client/app
// closed the socket, process exited, phone suspended, network dropped).
func isExpectedClose(err error) bool {
	if errors.Is(err, io.EOF) || errors.Is(err, net.ErrClosed) {
		return true
	}
	msg := err.Error()
	return strings.Contains(msg, "received close frame") ||
		strings.Contains(msg, "EOF") ||
		strings.Contains(msg, "connection reset") ||
		strings.Contains(msg, "broken pipe")
}

// Conn wraps a websocket connection with a serialized write pump.
type Conn struct {
	ws        *websocket.Conn
	send      chan []byte
	hub       *Hub
	role      string // "extension" | "client"
	sessionID string // set for extension connections
	closeOnce sync.Once
	done      chan struct{}
}

func newConn(ws *websocket.Conn, hub *Hub) *Conn {
	c := &Conn{ws: ws, send: make(chan []byte, 512), hub: hub, done: make(chan struct{})}
	interval, timeout := hub.pingConfig()
	go c.writePump()
	if interval > 0 {
		go c.pingLoop(interval, timeout)
	}
	return c
}

// pingLoop periodically pings the peer; an unresponsive connection (half-open
// socket after sleep/network loss, dead process) is closed so readPump exits
// and the hub can clean up its registration/state.
func (c *Conn) pingLoop(interval, timeout time.Duration) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-c.done:
			return
		case <-t.C:
			ctx, cancel := context.WithTimeout(context.Background(), timeout)
			err := c.ws.Ping(ctx)
			cancel()
			if err != nil {
				log.Printf("ping failed (%v), closing connection", err)
				// CloseNow (no close handshake): the peer is unresponsive, a
				// graceful Close would block waiting for its reply.
				_ = c.ws.CloseNow()
				return
			}
		}
	}
}

func (c *Conn) writePump() {
	ctx := context.Background()
	for data := range c.send {
		ctxW, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := c.ws.Write(ctxW, websocket.MessageText, data)
		cancel()
		if err != nil {
			log.Printf("writePump error (%s session=%s): %v", c.role, c.sessionID, err)
			break
		}
	}
	c.ws.Close(websocket.StatusNormalClosure, "")
}

func (c *Conn) readPump() {
	// Session history (register) and event payloads can be large; lift the
	// default 32KB read limit so long conversations don't get disconnected.
	c.ws.SetReadLimit(16 << 20) // 16 MiB
	ctx := context.Background()
	for {
		_, data, err := c.ws.Read(ctx)
		if err != nil {
			if verboseLog || !isExpectedClose(err) {
				log.Printf("readPump ended (%s session=%s): %v", c.role, c.sessionID, err)
			}
			break
		}
		var msg Message
		if err := json.Unmarshal(data, &msg); err != nil {
			continue
		}
		c.hub.handle(c, &msg)
	}
	c.hub.disconnect(c)
}

func (c *Conn) sendMsg(m *Message) {
	data, err := json.Marshal(m)
	if err != nil {
		return
	}
	select {
	case c.send <- data:
	default:
		log.Printf("slow conn, dropping message type=%s", m.Type)
	}
}

func (c *Conn) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		close(c.send)
	})
}