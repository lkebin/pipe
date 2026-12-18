package main

import (
	"encoding/json"
	"fmt"
	"sync"
)

// Hub aggregates extension registrations and routes messages between
// pi extensions (live sessions) and iOS clients.
type Hub struct {
	mu         sync.Mutex
	token      string
	extensions map[string]*Conn            // sessionID -> extension conn
	clients    map[*Conn]struct{}          // iOS connections
	subs       map[*Conn]map[string]bool   // client -> subscribed sessionIDs
	meta       map[string]SessionMeta      // sessionID -> metadata
	history    map[string]json.RawMessage  // sessionID -> latest (tail) history page
	histPage   map[string]pageInfo         // sessionID -> pagination cursor of latest page
	pending      map[string]pendingHistory // reqId -> requester for in-flight get_history
	pendingOrder []string                 // FIFO order of pending reqIds (legacy fallback)
}

type pageInfo struct {
	HasMore bool
	Before  string
	Total   int
}

type pendingHistory struct {
	conn    *Conn
	session string
	latest  bool // request had no `before` cursor (i.e. tail/latest page)
}

func newHub(token string) *Hub {
	return &Hub{
		token:        token,
		extensions:   make(map[string]*Conn),
		clients:      make(map[*Conn]struct{}),
		subs:         make(map[*Conn]map[string]bool),
		meta:         make(map[string]SessionMeta),
		history:      make(map[string]json.RawMessage),
		histPage:     make(map[string]pageInfo),
		pending:      make(map[string]pendingHistory),
		pendingOrder: nil,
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
		h.meta[c.sessionID] = meta
		if m.History != nil {
			h.history[c.sessionID] = m.History
			h.histPage[c.sessionID] = pageInfo{HasMore: m.HasMore, Before: m.Before, Total: m.Total}
		}
		h.broadcastSessions()
	case "event":
		if c.sessionID == "" {
			return
		}
		h.broadcastEvent(c.sessionID, m.Event)
	case "history":
		// History page from the extension (response to get_history). Route it
		// back ONLY to the requester; only tail pages refresh the cache.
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
				if payload != nil && m.Before == "" {
					h.history[c.sessionID] = payload
					h.histPage[c.sessionID] = pageInfo{HasMore: m.HasMore, Before: m.Before, Total: m.Total}
				}
				return
			}
		}
		p, ok := h.pending[m.ReqID]
		if !ok {
			return // request already gone (client disconnected / stale)
		}
		h.dropPending(m.ReqID)
		if p.latest && payload != nil {
			h.history[c.sessionID] = payload
			h.histPage[c.sessionID] = pageInfo{HasMore: m.HasMore, Before: m.Before, Total: m.Total}
		}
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
			h.meta[c.sessionID] = meta
			h.broadcastSessions()
		}
	case "meta":
		if m.Session != nil {
			if meta, ok := h.meta[c.sessionID]; ok {
				meta.Name = m.Session.Name
				h.meta[c.sessionID] = meta
				h.broadcastSessions()
			}
		}
	}
}

func (h *Hub) handleClient(c *Conn, m *Message) {
	switch m.Type {
	case "list_sessions":
		list := make([]SessionMeta, 0, len(h.meta))
		for _, meta := range h.meta {
			list = append(list, meta)
		}
		c.sendMsg(&Message{Type: "sessions", Sessions: list})
	case "open_session":
		if h.subs[c] == nil {
			h.subs[c] = make(map[string]bool)
		}
		h.subs[c][m.SessionID] = true
		// Cached history is NOT pushed here: the client requests the fresh page
		// itself via get_history (correlated by reqId), which also handles the
		// offline fallback. Pushing a cache that may be stale caused races.
		if meta, ok := h.meta[m.SessionID]; ok {
			c.sendMsg(&Message{Type: "status", SessionID: m.SessionID, Status: meta.Status})
		}
	case "get_history":
		// Client-driven history request. Correlate the response with reqId and
		// route it back to this client only.
		reqID := m.ReqID
		if reqID == "" {
			reqID = fmt.Sprintf("srv-%d", len(h.pending)+1)
		}
		if ext, ok := h.extensions[m.SessionID]; ok {
			h.pending[reqID] = pendingHistory{conn: c, session: m.SessionID, latest: m.Before == ""}
			h.pendingOrder = append(h.pendingOrder, reqID)
			ext.sendMsg(&Message{Type: "get_history", SessionID: m.SessionID, Limit: m.Limit, Before: m.Before, ReqID: reqID})
		} else if hist, ok := h.history[m.SessionID]; ok {
			hpg := h.histPage[m.SessionID]
			c.sendMsg(&Message{Type: "history", SessionID: m.SessionID, ReqID: reqID, Entries: hist, HasMore: hpg.HasMore, Before: hpg.Before, Total: hpg.Total})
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
	list := make([]SessionMeta, 0, len(h.meta))
	for _, meta := range h.meta {
		list = append(list, meta)
	}
	for c := range h.clients {
		c.sendMsg(&Message{Type: "sessions", Sessions: list})
	}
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