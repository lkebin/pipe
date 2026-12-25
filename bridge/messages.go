package main

import "encoding/json"

// Wire messages. One JSON object per WS text frame.
// Extension<->bridge and bridge<->iOS share the same envelope; `type` discriminates.

type SessionMeta struct {
	ID          string `json:"id"`
	Name        string `json:"name,omitempty"`
	Cwd         string `json:"cwd,omitempty"`
	Model       string `json:"model,omitempty"`
	SessionFile string `json:"sessionFile,omitempty"`
	Status      string `json:"status,omitempty"` // idle | running | offline
}

type ImageBlock struct {
	Data     string `json:"data"`
	MimeType string `json:"mimeType"`
}

type Message struct {
	Type      string          `json:"type"`
	Role      string          `json:"role,omitempty"` // extension | client
	Token     string          `json:"token,omitempty"`
	SessionID string          `json:"sessionID,omitempty"`
	Session   *SessionMeta    `json:"session,omitempty"`
	Sessions  []SessionMeta   `json:"sessions,omitempty"`
	History   json.RawMessage `json:"history,omitempty"`
	Entries   json.RawMessage `json:"entries,omitempty"`
	Event     json.RawMessage `json:"event,omitempty"`
	Message   string          `json:"message,omitempty"`
	Images    []ImageBlock    `json:"images,omitempty"`
	Usage     json.RawMessage `json:"usage,omitempty"`
	EntryID   string          `json:"entryId,omitempty"`
	Entry     json.RawMessage `json:"entry,omitempty"`
	Thinking  string          `json:"thinking,omitempty"`
	HasMore   bool            `json:"hasMore,omitempty"`
	Before    string          `json:"before,omitempty"`
	Total     int             `json:"total,omitempty"`
	Limit     int             `json:"limit,omitempty"`
	ReqID     string          `json:"reqId,omitempty"`
	Status    string          `json:"status,omitempty"`
	Error     string          `json:"error,omitempty"`
	Path      string          `json:"path,omitempty"`
	Parent    string          `json:"parent,omitempty"`
	Name      string          `json:"name,omitempty"`
	Dirs      []DirEntry      `json:"dirs,omitempty"`
	Tmux      string          `json:"tmux,omitempty"`
	Models    json.RawMessage `json:"models,omitempty"`
	Current   string          `json:"current,omitempty"`
	Provider  string          `json:"provider,omitempty"`
	ModelID   string          `json:"modelId,omitempty"`
}

// DirEntry is one subdirectory name in a list_dirs response.
type DirEntry struct {
	Name string `json:"name"`
}
