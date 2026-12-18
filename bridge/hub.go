package main

import (
	"encoding/json"
	"fmt"
	"sort"
	"sync"
	"time"
)


// Hub aggregates extension registrations and routes messages between
// pi extensions (live sessions) and iOS clients.
type Hub struct {
	mu         sync.Mutex
	token      string
	extensions map[string]*Conn            // sessionID -> extension conn
	clients    map[*Conn]struct{}          // iOS connections
	subs       map[*Conn]map[string]bool   // client -> subscribed sessionIDs
	meta         map[string]SessionMeta      // sessionID -> metadata
	pending      map[string]pendingHistory // reqId -> requester for in-flight get_history
	pendingOrder []string                 // FIFO order of pending reqIds (legacy fallback)
	seq          uint64                   // monotonic counter for server-assigned reqIds
	offlineGrace time.Duration            // how long an offline session stays listed
	pingInterval time.Duration            // websocket liveness probe interval (0 = disabled)
	pingTimeout  time.Duration            // how long to wait for a pong
}

func (h *Hub) pingConfig() (interval, timeout time.Duration) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.pingInterval, h.pingTimeout
}

type pendingHistory struct {
	conn    *Conn
	session string
}

func newHub(token string) *Hub {
	return &Hub{
		token:        token,
		extensions:   make(map[string]*Conn),
		clients:      make(map[*Conn]struct{}),
		subs:         make(map[*Conn]map[string]bool),
		meta:         make(map[string]SessionMeta),
		pending:      make(map[string]pendingHistory),
		pendingOrder: nil,
		offlineGrace: 8 * time.Second,
		pingInterval: 20 * time.Second,
		pingTimeout:  8 * time.Second,
	}
}

func (h *Hub) dropPending(reqID string) {
	delete(h.pending, reqID)
	for i, id := range h.pendingOrder {
		if id == reqID {
			h.pendingOrder = append(h.pendingOrder[:i], h.pendingOrder[i+1:]...)
			break
		}
	}
}

func (h *Hub) handle(c *Conn, m *Message) {
	h.mu.Lock()
	defer h.mu.Unlock()

	// First message must authenticate and declare role.
	if c.role == "" {
		if m.Token != h.token {
			c.sendMsg(&Message{Type: "error", Error: "invalid token"})
			c.close()
			return
		}
		switch m.Role {
		case "extension":
			c.role = "extension"
		case "client":
			c.role = "client"
			h.clients[c] = struct{}{}
			c.sendMsg(&Message{Type: "hello_ack"})
		default:
			c.sendMsg(&Message{Type: "error", Error: "unknown role"})
			c.close()
			return
		}
	}

	if c.role == "extension" {
		h.handleExtension(c, m)
	} else {
		h.handleClient(c, m)
	}
}

func (h *Hub) handleExtension(c *Conn, m *Message) {
	switch m.Type {
	case "register":
		if m.Session == nil {
			return
		}
		c.sessionID = m.Session.ID
		h.extensions[c.sessionID] = c
		meta := *m.Session
		if meta.Status == "" {
			meta.Status = "idle"
		}
		meta.LastActive = time.Now().UnixMilli()
		h.meta[c.sessionID] = meta
		h.broadcastSessions()
	case "event":
		if c.sessionID == "" {
			return
		}
		// Track activity for sorting without broadcasting on every event.
		if meta, ok := h.meta[c.sessionID]; ok {
			meta.LastActive = time.Now().UnixMilli()
			h.meta[c.sessionID] = meta
		}
		h.broadcastEvent(c.sessionID, m.Event)
	case "history":
		// History page from the extension (response to get_history). Route it
		// back ONLY to the requester; the bridge keeps no copy.
		if c.sessionID == "" {
			return
		}
		payload := m.Entries
		if payload == nil {
			payload = m.History
		}
		if m.ReqID == "" {
			// Legacy extension that doesn't echo reqId: fall back to the oldest
			// pending request for this session (FIFO).
			for _, id := range h.pendingOrder {
				if p, ok := h.pending[id]; ok && p.session == c.sessionID {
					m.ReqID = id
					break
				}
			}
			if m.ReqID == "" {
				return
			}
		}
		p, ok := h.pending[m.ReqID]
		if !ok {
			return // request already gone (client disconnected / stale)
		}
		h.dropPending(m.ReqID)
		p.conn.sendMsg(&Message{Type: "history", SessionID: c.sessionID, ReqID: m.ReqID, Entries: payload, HasMore: m.HasMore, Before: m.Before, Total: m.Total})
	case "thinking":
		// On-demand full thinking for one entry, routed back to subscribers.
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "thinking", SessionID: c.sessionID, EntryID: m.EntryID, Thinking: m.Thinking})
			}
		}
	case "entry":
		// On-demand full entry (thinking / tool args / tool result), to subscribers.
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "entry", SessionID: c.sessionID, EntryID: m.EntryID, Entry: m.Entry})
			}
		}
	case "status":
		if meta, ok := h.meta[c.sessionID]; ok {
			meta.Status = m.Status
			meta.LastActive = time.Now().UnixMilli()
			h.meta[c.sessionID] = meta
			h.broadcastSessions()
		}
	case "meta":
		if m.Session != nil {
			if meta, ok := h.meta[c.sessionID]; ok {
				meta.Name = m.Session.Name
				meta.LastActive = time.Now().UnixMilli()
				h.meta[c.sessionID] = meta
				h.broadcastSessions()
			}
		}
	}
}

func (h *Hub) handleClient(c *Conn, m *Message) {
	switch m.Type {
	case "list_sessions":
		c.sendMsg(&Message{Type: "sessions", Sessions: h.sortedSessionsLocked()})
	case "open_session":
		if h.subs[c] == nil {
			h.subs[c] = make(map[string]bool)
		}
		h.subs[c][m.SessionID] = true
		// No history push here: the client fetches pages itself via get_history.
		if meta, ok := h.meta[m.SessionID]; ok {
			c.sendMsg(&Message{Type: "status", SessionID: m.SessionID, Status: meta.Status})
		}
	case "get_history":
		// Client-driven history request. Correlate the response with reqId and
		// route it back to this client only.
		reqID := m.ReqID
		if reqID == "" {
			h.seq++
			reqID = fmt.Sprintf("srv-%d", h.seq)
		}
		if ext, ok := h.extensions[m.SessionID]; ok {
			h.pending[reqID] = pendingHistory{conn: c, session: m.SessionID}
			h.pendingOrder = append(h.pendingOrder, reqID)
			ext.sendMsg(&Message{Type: "get_history", SessionID: m.SessionID, Limit: m.Limit, Before: m.Before, ReqID: reqID})
		} else {
			// Extension offline — no history available (bridge caches nothing).
			// Reply with an error so the client releases its pending request.
			c.sendMsg(&Message{Type: "error", Error: "session offline", SessionID: m.SessionID, ReqID: reqID})
		}
	case "get_thinking":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: "get_thinking", SessionID: m.SessionID, EntryID: m.EntryID})
		}
	case "get_entry":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: "get_entry", SessionID: m.SessionID, EntryID: m.EntryID})
		}
	case "close_session":
		delete(h.subs[c], m.SessionID)
	case "prompt", "steer", "abort", "compact", "name":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: m.Type, SessionID: m.SessionID, Message: m.Message})
		} else {
			c.sendMsg(&Message{Type: "error", Error: "session not connected", SessionID: m.SessionID})
		}
	}
}

func (h *Hub) broadcastEvent(sessionID string, event json.RawMessage) {
	for c := range h.clients {
		if h.subs[c][sessionID] {
			c.sendMsg(&Message{Type: "event", SessionID: sessionID, Event: event})
		}
	}
}

func (h *Hub) broadcastSessions() {
	list := h.sortedSessionsLocked()
	for c := range h.clients {
		c.sendMsg(&Message{Type: "sessions", Sessions: list})
	}
}

func statusRank(s string) int {
	switch s {
	case "running":
		return 0
	case "idle":
		return 1
	default: // offline
		return 2
	}
}

// sortedSessionsLocked returns sessions in display order: active (running, idle)
// first, most recently active first, then by name. Caller must hold h.mu.
func (h *Hub) sortedSessionsLocked() []SessionMeta {
	list := make([]SessionMeta, 0, len(h.meta))
	for _, meta := range h.meta {
		list = append(list, meta)
	}
	sort.Slice(list, func(i, j int) bool {
		ri, rj := statusRank(list[i].Status), statusRank(list[j].Status)
		if ri != rj {
			return ri < rj
		}
		if list[i].LastActive != list[j].LastActive {
			return list[i].LastActive > list[j].LastActive
		}
		si, sj := list[i].Name, list[j].Name
		if si == "" {
			si = list[i].ID
		}
		if sj == "" {
			sj = list[j].ID
		}
		return si < sj
	})
	return list
}

func (h *Hub) disconnect(c *Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if c.role == "extension" && c.sessionID != "" {
		if h.extensions[c.sessionID] == c {
			delete(h.extensions, c.sessionID)
			if meta, ok := h.meta[c.sessionID]; ok {
				meta.Status = "offline"
				h.meta[c.sessionID] = meta
				// Prune shortly after disconnect unless the extension reconnects.
				sid := c.sessionID
				time.AfterFunc(h.offlineGrace, func() {
					h.mu.Lock()
					defer h.mu.Unlock()
					if m, ok := h.meta[sid]; ok && m.Status == "offline" && h.extensions[sid] == nil {
						delete(h.meta, sid)
						h.broadcastSessions()
					}
				})
			}
			// Fail in-flight history requests for this session so clients
			// stop waiting (they keep their existing chat on error).
			for _, id := range append([]string(nil), h.pendingOrder...) {
				if p, ok := h.pending[id]; ok && p.session == c.sessionID {
					h.dropPending(id)
					p.conn.sendMsg(&Message{Type: "error", Error: "session offline", SessionID: c.sessionID, ReqID: id})
				}
			}
			h.broadcastSessions()
		}
	}
	delete(h.clients, c)
	delete(h.subs, c)
	for id, p := range h.pending {
		if p.conn == c {
			h.dropPending(id)
		}
	}
	c.close()
}