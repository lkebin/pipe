package main

import (
	"crypto/subtle"
	"encoding/json"
	"fmt"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Hub aggregates extension registrations and routes messages between
// pi extensions (live sessions) and iOS clients.
type Hub struct {
	mu           sync.Mutex
	token        string
	extensions   map[string]*Conn           // sessionID -> extension conn
	clients      map[*Conn]struct{}         // iOS connections
	subs         map[*Conn]map[string]bool  // client -> subscribed sessionIDs
	meta         map[string]SessionMeta     // sessionID -> metadata
	usage        map[string]json.RawMessage // sessionID -> latest context usage
	pending      map[string]pendingHistory  // reqId -> requester for in-flight get_history
	pendingOrder []string                   // FIFO order of pending reqIds (legacy fallback)
	seq          uint64                     // monotonic counter for server-assigned reqIds
	offlineGen   map[string]int             // invalidates stale offline-grace timers
	offlineGrace time.Duration              // how long an offline session stays listed
	authTimeout  time.Duration              // first-frame deadline for new connections
	pingInterval time.Duration              // websocket liveness probe interval (0 = disabled)
	pingTimeout  time.Duration              // how long to wait for a pong
}

// connInfo returns the connection's role/session under the hub lock (for logs
// outside the hub's critical sections).
func (h *Hub) connInfo(c *Conn) (role, session string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return c.role, c.sessionID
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
		offlineGen:   make(map[string]int),
		extensions:   make(map[string]*Conn),
		clients:      make(map[*Conn]struct{}),
		subs:         make(map[*Conn]map[string]bool),
		meta:         make(map[string]SessionMeta),
		usage:        make(map[string]json.RawMessage),
		pending:      make(map[string]pendingHistory),
		pendingOrder: nil,
		offlineGrace: 8 * time.Second,
		authTimeout:  10 * time.Second,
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
		if subtle.ConstantTimeCompare([]byte(m.Token), []byte(h.token)) != 1 {
			logger.Warn("auth failed: invalid token", "component", "hub",
				"remote", c.remote, "role", m.Role)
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
			logger.Debug("client connected", "component", "hub", "remote", c.remote)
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
		// Re-registering under a new session ID must not leave the old mapping
		// pointing at this (still alive, later closed) connection.
		if old := c.sessionID; old != "" && old != m.Session.ID {
			if h.extensions[old] == c {
				delete(h.extensions, old)
				delete(h.usage, old)
				delete(h.meta, old)
			}
		}
		c.sessionID = m.Session.ID
		h.extensions[c.sessionID] = c
		meta := *m.Session
		if meta.Status == "" {
			meta.Status = "idle"
		}
		h.meta[c.sessionID] = meta
		logger.Debug("extension registered", "component", "hub",
			"session", meta.ID, "remote", c.remote, "status", meta.Status)
		h.broadcastSessions()
		// Let clients already viewing this session know it is back (e.g. after /reload).
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "status", SessionID: c.sessionID, Status: meta.Status})
			}
		}
	case "event":
		if c.sessionID == "" {
			return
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
			h.meta[c.sessionID] = meta
			h.broadcastSessions()
		}
	case "usage":
		if c.sessionID == "" || len(m.Usage) == 0 {
			return
		}
		h.usage[c.sessionID] = m.Usage
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "usage", SessionID: c.sessionID, Usage: m.Usage})
			}
		}
	case "models":
		if c.sessionID == "" {
			return
		}
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "models", SessionID: c.sessionID, ReqID: m.ReqID, Current: m.Current, Models: m.Models})
			}
		}
	case "model_changed":
		if c.sessionID == "" {
			return
		}
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "model_changed", SessionID: c.sessionID, ReqID: m.ReqID, Provider: m.Provider, ModelID: m.ModelID})
			}
		}
	case "error":
		// Extension-reported error (e.g. set_model failed); route to subscribers.
		if c.sessionID == "" {
			return
		}
		for cl := range h.clients {
			if h.subs[cl][c.sessionID] {
				cl.sendMsg(&Message{Type: "error", SessionID: c.sessionID, ReqID: m.ReqID, Error: m.Error})
			}
		}
	case "meta":
		if m.Session != nil {
			if meta, ok := h.meta[c.sessionID]; ok {
				meta.Name = m.Session.Name
				if m.Session.Cwd != "" {
					meta.Cwd = m.Session.Cwd
				}
				if m.Session.Model != "" {
					meta.Model = m.Session.Model
				}
				if m.Session.SessionFile != "" {
					meta.SessionFile = m.Session.SessionFile
				}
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
	case "list_dirs":
		path, parent, dirs, err := listDirs(m.Path)
		if err != nil {
			c.sendMsg(&Message{Type: "error", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		c.sendMsg(&Message{Type: "dirs", ReqID: m.ReqID, Path: path, Parent: parent, Dirs: dirs})
	case "mkdir":
		path, err := makeSessionDir(m.Parent, m.Name)
		if err != nil {
			c.sendMsg(&Message{Type: "error", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		c.sendMsg(&Message{Type: "mkdir_ok", ReqID: m.ReqID, Path: path})
	case "create_session":
		tmuxName, err := createSession(m.Path, m.Name)
		if err != nil {
			logger.Warn("create_session failed", "component", "session", "cwd", m.Path, "err", err)
			c.sendMsg(&Message{Type: "error", ReqID: m.ReqID, Error: err.Error()})
			return
		}
		logger.Info("session created", "component", "session", "cwd", m.Path, "name", m.Name, "tmux", tmuxName)
		c.sendMsg(&Message{Type: "session_created", ReqID: m.ReqID, Tmux: tmuxName})
	case "open_session":
		if h.subs[c] == nil {
			h.subs[c] = make(map[string]bool)
		}
		h.subs[c][m.SessionID] = true
		// No history push here: the client fetches pages itself via get_history.
		if meta, ok := h.meta[m.SessionID]; ok {
			c.sendMsg(&Message{Type: "status", SessionID: m.SessionID, Status: meta.Status})
		}
		if u, ok := h.usage[m.SessionID]; ok && len(u) > 0 {
			c.sendMsg(&Message{Type: "usage", SessionID: m.SessionID, Usage: u})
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
			_, dup := h.pending[reqID]
			if !dup && len(h.pending) >= 1024 {
				c.sendMsg(&Message{Type: "error", ReqID: reqID, SessionID: m.SessionID, Error: "too many pending requests"})
				return
			}
			if !dup {
				h.pendingOrder = append(h.pendingOrder, reqID)
			}
			h.pending[reqID] = pendingHistory{conn: c, session: m.SessionID}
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
	case "get_usage":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: "get_usage", SessionID: m.SessionID})
		}
	case "get_entry":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: "get_entry", SessionID: m.SessionID, EntryID: m.EntryID})
		}
	case "close_session":
		delete(h.subs[c], m.SessionID)
	case "list_models", "set_model":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: m.Type, SessionID: m.SessionID, ReqID: m.ReqID, Provider: m.Provider, ModelID: m.ModelID})
		} else {
			c.sendMsg(&Message{Type: "error", ReqID: m.ReqID, SessionID: m.SessionID, Error: "session not connected"})
		}
	case "prompt", "steer", "followup", "abort", "compact", "reload", "name":
		if ext, ok := h.extensions[m.SessionID]; ok {
			ext.sendMsg(&Message{Type: m.Type, SessionID: m.SessionID, Message: m.Message, Images: m.Images})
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

// sortedSessionsLocked returns sessions in a stable display order (by name /
// display title, case-insensitive). Status or activity changes must NOT
// reorder the list — clients would see rows jumping around constantly.
func (h *Hub) sortedSessionsLocked() []SessionMeta {
	list := make([]SessionMeta, 0, len(h.meta))
	for _, meta := range h.meta {
		list = append(list, meta)
	}
	sort.Slice(list, func(i, j int) bool {
		ki, kj := sessionSortKey(list[i]), sessionSortKey(list[j])
		if ki != kj {
			return ki < kj
		}
		return list[i].ID < list[j].ID
	})
	return list
}

func sessionSortKey(m SessionMeta) string {
	if m.Name != "" {
		return strings.ToLower(m.Name)
	}
	if m.Cwd != "" {
		return strings.ToLower(filepath.Base(m.Cwd))
	}
	return strings.ToLower(m.ID)
}

func (h *Hub) disconnect(c *Conn) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if c.role == "extension" && c.sessionID != "" {
		if h.extensions[c.sessionID] == c {
			delete(h.extensions, c.sessionID)
			delete(h.usage, c.sessionID)
			if meta, ok := h.meta[c.sessionID]; ok {
				meta.Status = "offline"
				h.meta[c.sessionID] = meta
				// Prune shortly after disconnect unless the extension reconnects.
				// The generation guards against an earlier timer firing after a
				// quick disconnect→reconnect→disconnect sequence.
				sid := c.sessionID
				h.offlineGen[sid]++
				gen := h.offlineGen[sid]
				time.AfterFunc(h.offlineGrace, func() {
					h.mu.Lock()
					defer h.mu.Unlock()
					if h.offlineGen[sid] != gen {
						return
					}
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
