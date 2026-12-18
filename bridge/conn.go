package main

import (
	"context"
	"encoding/json"
	"log"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// Conn wraps a websocket connection with a serialized write pump.
type Conn struct {
	ws        *websocket.Conn
	send      chan []byte
	hub       *Hub
	role      string // "extension" | "client"
	sessionID string // set for extension connections
	closeOnce sync.Once
}

func newConn(ws *websocket.Conn, hub *Hub) *Conn {
	c := &Conn{ws: ws, send: make(chan []byte, 512), hub: hub}
	go c.writePump()
	return c
}

func (c *Conn) writePump() {
	ctx := context.Background()
	for data := range c.send {
		ctxW, cancel := context.WithTimeout(ctx, 10*time.Second)
		err := c.ws.Write(ctxW, websocket.MessageText, data)
		cancel()
		if err != nil {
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
	c.closeOnce.Do(func() { close(c.send) })
}