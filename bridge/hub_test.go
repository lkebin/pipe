package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

type testEnv struct {
	hub *Hub
	url string
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	hub := newHub("tok")
	mux := http.NewServeMux()
	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{InsecureSkipVerify: true})
		if err != nil {
			return
		}
		c := newConn(ws, hub)
		c.readPump()
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return &testEnv{hub: hub, url: "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"}
}

type testClient struct {
	t     *testing.T
	c     *websocket.Conn
	inbox chan map[string]any
}

func (e *testEnv) dial(t *testing.T, first map[string]any) *testClient {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, e.url, nil)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	tc := &testClient{t: t, c: c, inbox: make(chan map[string]any, 128)}
	go func() {
		for {
			_, data, err := c.Read(context.Background())
			if err != nil {
				close(tc.inbox)
				return
			}
			var m map[string]any
			if json.Unmarshal(data, &m) == nil {
				tc.inbox <- m
			}
		}
	}()
	t.Cleanup(func() { c.Close(websocket.StatusNormalClosure, "") })
	if first != nil {
		tc.send(first)
	}
	return tc
}

func (tc *testClient) send(m map[string]any) {
	tc.t.Helper()
	data, _ := json.Marshal(m)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := tc.c.Write(ctx, websocket.MessageText, data); err != nil {
		tc.t.Fatalf("write: %v", err)
	}
}

func (tc *testClient) next() map[string]any {
	tc.t.Helper()
	select {
	case m, ok := <-tc.inbox:
		if !ok {
			tc.t.Fatal("connection closed while waiting for message")
		}
		return m
	case <-time.After(2 * time.Second):
		tc.t.Fatal("timeout waiting for message")
	}
	return nil
}

// expect returns the next message of the given type, skipping others.
func (tc *testClient) expect(typ string) map[string]any {
	tc.t.Helper()
	for {
		m := tc.next()
		if m["type"] == typ {
			return m
		}
	}
}

// expectNoType drains messages for d and fails if one of type typ arrives.
func (tc *testClient) expectNoType(typ string, d time.Duration) {
	tc.t.Helper()
	deadline := time.After(d)
	for {
		select {
		case m, ok := <-tc.inbox:
			if !ok {
				return
			}
			if m["type"] == typ {
				tc.t.Fatalf("unexpected %q message: %v", typ, m)
			}
		case <-deadline:
			return
		}
	}
}

func (e *testEnv) dialExtension(t *testing.T, sessionID string) *testClient {
	return e.dial(t, map[string]any{
		"type":  "register",
		"role":  "extension",
		"token": "tok",
		"session": map[string]any{
			"id":  sessionID,
			"cwd": "/tmp/proj",
		},
		"status": "idle",
	})
}

func (e *testEnv) dialClient(t *testing.T) *testClient {
	c := e.dial(t, map[string]any{"type": "hello", "role": "client", "token": "tok"})
	c.expect("hello_ack")
	return c
}

func TestAuthInvalidToken(t *testing.T) {
	env := newTestEnv(t)
	c := env.dial(t, map[string]any{"type": "hello", "role": "client", "token": "wrong"})
	m := c.expect("error")
	if m["error"] != "invalid token" {
		t.Fatalf("got error %v", m["error"])
	}
}

func TestRegisterAndListSessions(t *testing.T) {
	env := newTestEnv(t)
	env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "list_sessions"})
	m := client.expect("sessions")
	list, _ := m["sessions"].([]any)
	if len(list) != 1 {
		t.Fatalf("want 1 session, got %v", m["sessions"])
	}
	s := list[0].(map[string]any)
	if s["id"] != "s1" || s["status"] != "idle" || s["cwd"] != "/tmp/proj" {
		t.Fatalf("unexpected session meta: %v", s)
	}
}

func TestEventOnlyToSubscribers(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	a := env.dialClient(t)
	a.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	a.expect("status")
	b := env.dialClient(t) // not subscribed
	ext.send(map[string]any{"type": "event", "sessionID": "s1", "event": map[string]any{"type": "agent_start"}})
	ev := a.expect("event")
	if ev["sessionID"] != "s1" {
		t.Fatalf("wrong sessionID: %v", ev)
	}
	b.expectNoType("event", 200*time.Millisecond)
}

func TestHistoryRoutedOnlyToRequester(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	a := env.dialClient(t)
	b := env.dialClient(t)
	for _, c := range []*testClient{a, b} {
		c.send(map[string]any{"type": "open_session", "sessionID": "s1"})
		c.expect("status")
	}
	a.send(map[string]any{"type": "get_history", "sessionID": "s1", "reqId": "r1", "limit": 100})
	req := ext.expect("get_history")
	if req["reqId"] != "r1" {
		t.Fatalf("extension got reqId %v", req["reqId"])
	}
	ext.send(map[string]any{
		"type": "history", "sessionID": "s1", "reqId": "r1",
		"entries": []any{map[string]any{"id": "e1"}}, "hasMore": true, "before": "e1", "total": 5,
	})
	h := a.expect("history")
	if h["reqId"] != "r1" {
		t.Fatalf("client got reqId %v", h["reqId"])
	}
	if _, ok := h["entries"]; !ok {
		t.Fatalf("history missing entries: %v", h)
	}
	b.expectNoType("history", 200*time.Millisecond)
}

func TestOfflineHistoryReturnsError(t *testing.T) {
	env := newTestEnv(t)
	client := env.dialClient(t)
	client.send(map[string]any{"type": "get_history", "sessionID": "gone", "reqId": "r9"})
	m := client.expect("error")
	if m["reqId"] != "r9" || m["error"] != "session offline" {
		t.Fatalf("unexpected error msg: %v", m)
	}
}

func TestExtensionDisconnectFailsPendingHistory(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	client.expect("status")
	client.send(map[string]any{"type": "get_history", "sessionID": "s1", "reqId": "r2"})
	ext.expect("get_history")
	ext.c.Close(websocket.StatusNormalClosure, "")
	// Client must get an error for its pending request instead of hanging forever.
	for {
		m := client.next()
		if m["type"] == "error" && m["reqId"] == "r2" {
			break
		}
	}
	// And the session is now offline.
	client.send(map[string]any{"type": "list_sessions"})
	for {
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		if len(list) == 1 && list[0].(map[string]any)["status"] == "offline" {
			break
		}
	}
}

func TestLegacyExtensionWithoutReqIdEcho(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	client.expect("status")
	client.send(map[string]any{"type": "get_history", "sessionID": "s1", "reqId": "r3"})
	ext.expect("get_history")
	// Old extension: omits reqId in response.
	ext.send(map[string]any{"type": "history", "sessionID": "s1", "entries": []any{}, "hasMore": false})
	h := client.expect("history")
	if h["reqId"] != "r3" {
		t.Fatalf("fallback should route with reqId r3, got %v", h["reqId"])
	}
}

func TestReRegisterReplacesExtensionConn(t *testing.T) {
	env := newTestEnv(t)
	old := env.dialExtension(t, "s1")
	// old connection stops responding: simulate by closing it.
	old.c.Close(websocket.StatusNormalClosure, "")
	client := env.dialClient(t)
	// wait until offline propagated
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		client.send(map[string]any{"type": "list_sessions"})
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		if len(list) == 1 && list[0].(map[string]any)["status"] == "offline" {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	fresh := env.dialExtension(t, "s1")
	client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	client.send(map[string]any{"type": "get_history", "sessionID": "s1", "reqId": "r4"})
	req := fresh.expect("get_history")
	if req["reqId"] != "r4" {
		t.Fatalf("fresh ext should receive request, got %v", req)
	}
	fresh.send(map[string]any{"type": "history", "sessionID": "s1", "reqId": "r4", "entries": []any{}})
	client.expect("history")
}

func TestSlowClientBuffered(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	client.expect("status")
	// Burst of events (larger than the old 64-message buffer) should all arrive.
	const n = 100
	for i := 0; i < n; i++ {
		ext.send(map[string]any{"type": "event", "sessionID": "s1", "event": map[string]any{"type": "message_update", "n": i}})
	}
	count := 0
	for count < n {
		client.expect("event")
		count++
	}
}

func TestSessionsSortedOnlineFirst(t *testing.T) {
	env := newTestEnv(t)
	extA := env.dialExtension(t, "a")
	time.Sleep(5 * time.Millisecond)
	env.dialExtension(t, "b")
	client := env.dialClient(t)
	extA.c.Close(websocket.StatusNormalClosure, "")
	// wait for "a" to be marked offline
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		client.send(map[string]any{"type": "list_sessions"})
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		if len(list) == 2 && list[0].(map[string]any)["id"] == "b" {
			if list[1].(map[string]any)["id"] != "a" || list[1].(map[string]any)["status"] != "offline" {
				t.Fatalf("unexpected order: %v", list)
			}
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("online session was not sorted before offline one")
}

func TestSessionsSortedByLastActive(t *testing.T) {
	env := newTestEnv(t)
	env.dialExtension(t, "older")
	time.Sleep(10 * time.Millisecond)
	env.dialExtension(t, "newer")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "list_sessions"})
	m := client.expect("sessions")
	list := m["sessions"].([]any)
	if list[0].(map[string]any)["id"] != "newer" || list[1].(map[string]any)["id"] != "older" {
		t.Fatalf("expected newer first, got %v", list)
	}
	// Re-registering "older" refreshes its LastActive → moves to the front.
	time.Sleep(10 * time.Millisecond)
	env.dialExtension(t, "older")
	client.send(map[string]any{"type": "list_sessions"})
	m = client.expect("sessions")
	list = m["sessions"].([]any)
	if list[0].(map[string]any)["id"] != "older" {
		t.Fatalf("expected re-registered session first, got %v", list)
	}
}

func TestOfflineSessionPrunedAfterGrace(t *testing.T) {
	env := newTestEnv(t)
	env.hub.mu.Lock()
	env.hub.offlineGrace = 150 * time.Millisecond
	env.hub.mu.Unlock()
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "list_sessions"})
	client.expect("sessions")
	ext.c.Close(websocket.StatusNormalClosure, "")
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		client.send(map[string]any{"type": "list_sessions"})
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		if len(list) == 0 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatal("offline session was not pruned after grace period")
}

// A connection that stops responding (no pong) is closed by the ping loop and
// its session is cleaned up — half-open sockets (sleep/network loss) don't
// linger as phantom sessions.
func TestPingTimeoutRemovesDeadSession(t *testing.T) {
	env := newTestEnv(t)
	env.hub.mu.Lock()
	env.hub.pingInterval = 80 * time.Millisecond
	env.hub.pingTimeout = 120 * time.Millisecond
	env.hub.offlineGrace = 100 * time.Millisecond
	env.hub.mu.Unlock()

	// "Dead" extension: registers then never reads (so coder/websocket never
	// processes server pings / never pongs).
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	dead, _, err := websocket.Dial(ctx, env.url, nil)
	if err != nil {
		t.Fatalf("dial dead: %v", err)
	}
	defer dead.Close(websocket.StatusNormalClosure, "")
	reg, _ := json.Marshal(map[string]any{
		"type": "register", "role": "extension", "token": "tok",
		"session": map[string]any{"id": "ghost"}, "status": "idle",
	})
	if err := dead.Write(ctx, websocket.MessageText, reg); err != nil {
		t.Fatalf("write: %v", err)
	}

	// Observer client should see "ghost" appear, then disappear after ping
	// timeout + offline grace.
	observer := env.dialClient(t)
	sawGhost := false
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		observer.send(map[string]any{"type": "list_sessions"})
		m := observer.expect("sessions")
		list, _ := m["sessions"].([]any)
		has := false
		for _, s := range list {
			if s.(map[string]any)["id"] == "ghost" {
				has = true
			}
		}
		if has {
			sawGhost = true
		} else if sawGhost {
			return // pruned after ping failure
		}
		time.Sleep(40 * time.Millisecond)
	}
	t.Fatalf("dead session not cleaned up (sawGhost=%v)", sawGhost)
}

// A healthy connection keeps answering pings (the test client reads, so the
// websocket library auto-pongs) and is not disconnected.
func TestPingKeepsHealthyConnection(t *testing.T) {
	env := newTestEnv(t)
	env.hub.mu.Lock()
	env.hub.pingInterval = 40 * time.Millisecond
	env.hub.pingTimeout = 100 * time.Millisecond
	env.hub.mu.Unlock()

	env.dialExtension(t, "alive")
	client := env.dialClient(t)
	time.Sleep(300 * time.Millisecond) // several ping rounds
	client.send(map[string]any{"type": "list_sessions"})
	m := client.expect("sessions")
	list, _ := m["sessions"].([]any)
	if len(list) != 1 || list[0].(map[string]any)["id"] != "alive" {
		t.Fatalf("healthy session should survive pings, got %v", list)
	}
}

func TestExtensionStatusBroadcast(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	ext.send(map[string]any{"type": "status", "sessionID": "s1", "status": "running"})
	// sessions broadcast should carry running
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		client.send(map[string]any{"type": "list_sessions"})
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		if len(list) == 1 && list[0].(map[string]any)["status"] == "running" {
			// open_session status also reports running
			client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
			st := client.expect("status")
			if st["status"] != "running" {
				t.Fatalf("open_session status = %v", st)
			}
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("running status not propagated")
}
