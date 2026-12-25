package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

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
	remote    string // peer address (host:port)
	closeOnce sync.Once
	done      chan struct{}
}

func newConn(ws *websocket.Conn, hub *Hub, remote string) *Conn {
	c := &Conn{ws: ws, send: make(chan []byte, 512), hub: hub, remote: remote, done: make(chan struct{})}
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
				role, session := c.hub.connInfo(c)
				logger.Warn("ping failed; closing connection", "component", "conn",
					"remote", c.remote, "role", role, "session", session, "err", err)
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
			role, session := c.hub.connInfo(c)
			logger.Warn("write failed", "component", "conn",
				"remote", c.remote, "role", role, "session", session, "err", err)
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
	first := true
	timeout := c.hub.authTimeout
	for {
		readCtx := ctx
		var cancel context.CancelFunc
		if first {
			// Unauthenticated connections must send their first frame promptly.
			readCtx, cancel = context.WithTimeout(ctx, timeout)
		}
		_, data, err := c.ws.Read(readCtx)
		if cancel != nil {
			cancel()
		}
		if err != nil {
			role, session := c.hub.connInfo(c)
			attrs := []any{"component", "conn", "remote", c.remote, "role", role, "session", session, "err", err}
			if isExpectedClose(err) {
				logger.Debug("connection closed", attrs...)
			} else {
				logger.Warn("connection closed unexpectedly", attrs...)
			}
			break
		}
		var msg Message
		if err := json.Unmarshal(data, &msg); err != nil {
			// Malformed frame: drop the connection (no junk-frame loops).
			logger.Warn("closing connection on malformed frame", "component", "conn", "remote", c.remote, "err", err)
			_ = c.ws.Close(websocket.StatusPolicyViolation, "malformed frame")
			break
		}
		c.hub.handle(c, &msg)
		first = false
		// Once the hub closes this connection (bad token / unknown role), stop
		// reading immediately instead of processing further buffered frames.
		select {
		case <-c.done:
			c.hub.disconnect(c)
			return
		default:
		}
	}
	c.hub.disconnect(c)
}

func (c *Conn) sendMsg(m *Message) {
	// Closed connections silently drop messages: sending on c.send after
	// close(c.send) would panic and take down the whole bridge.
	select {
	case <-c.done:
		return
	default:
	}
	data, err := json.Marshal(m)
	if err != nil {
		return
	}
	select {
	case c.send <- data:
	default:
		logger.Warn("slow connection; dropping message", "component", "conn",
			"remote", c.remote, "type", m.Type)
	}
}

func (c *Conn) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		close(c.send)
	})
}
