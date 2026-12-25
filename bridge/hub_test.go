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
		c := newConn(ws, hub, "")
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

func TestSessionsSortedByNameStable(t *testing.T) {
	env := newTestEnv(t)
	register := func(id, cwd string) *testClient {
		return env.dial(t, map[string]any{
			"type": "register", "role": "extension", "token": "tok",
			"session": map[string]any{"id": id, "cwd": cwd}, "status": "idle",
		})
	}
	extB := register("b", "/tmp/zeta")
	time.Sleep(5 * time.Millisecond)
	register("a", "/tmp/alpha")
	client := env.dialClient(t)
	ids := func() []string {
		client.send(map[string]any{"type": "list_sessions"})
		m := client.expect("sessions")
		list, _ := m["sessions"].([]any)
		out := make([]string, 0, len(list))
		for _, s := range list {
			out = append(out, s.(map[string]any)["id"].(string))
		}
		return out
	}
	got := ids()
	if len(got) != 2 || got[0] != "a" || got[1] != "b" {
		t.Fatalf("expected alphabetical [a b], got %v", got)
	}
	// Status changes must NOT reorder the list.
	extB.send(map[string]any{"type": "status", "sessionID": "b", "status": "running"})
	time.Sleep(50 * time.Millisecond)
	got = ids()
	if len(got) != 2 || got[0] != "a" || got[1] != "b" {
		t.Fatalf("status change must not reorder, got %v", got)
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

func TestFollowupForwarded(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "followup", "sessionID": "s1", "message": "next task"})
	req := ext.expect("followup")
	if req["message"] != "next task" || req["sessionID"] != "s1" {
		t.Fatalf("unexpected followup message: %v", req)
	}
}

func TestPromptImagesForwarded(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{
		"type": "prompt", "sessionID": "s1", "message": "look at this",
		"images": []map[string]any{{"data": "aGVsbG8=", "mimeType": "image/jpeg"}},
	})
	req := ext.expect("prompt")
	imgs, _ := req["images"].([]any)
	if len(imgs) != 1 {
		t.Fatalf("images not forwarded: %v", req)
	}
	img := imgs[0].(map[string]any)
	if img["data"] != "aGVsbG8=" || img["mimeType"] != "image/jpeg" {
		t.Fatalf("unexpected image block: %v", img)
	}
}

func TestUsageBroadcastAndCachedOnOpen(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	client := env.dialClient(t)
	client.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	ext.send(map[string]any{"type": "usage", "sessionID": "s1",
		"usage": map[string]any{"tokens": 1234, "contextWindow": 100000, "percent": 1.23}})
	// skip any initial messages (status) until usage
	var msg map[string]any
	for i := 0; i < 5; i++ {
		msg = client.expect("usage")
		break
	}
	u, _ := msg["usage"].(map[string]any)
	if u["contextWindow"].(float64) != 100000 {
		t.Fatalf("usage not broadcast: %v", msg)
	}
	// A second client opening the session gets the cached latest usage.
	c2 := env.dialClient(t)
	c2.send(map[string]any{"type": "open_session", "sessionID": "s1"})
	got := c2.expect("usage")
	if got["sessionID"] != "s1" || got["usage"] == nil {
		t.Fatalf("cached usage missing on open_session: %v", got)
	}
	// get_usage from a client is forwarded to the extension.
	client.send(map[string]any{"type": "get_usage", "sessionID": "s1"})
	req := ext.expect("get_usage")
	if req["sessionID"] != "s1" {
		t.Fatalf("unexpected get_usage: %v", req)
	}
}

func TestModelCommandsRouted(t *testing.T) {
	env := newTestEnv(t)
	ext := env.dialExtension(t, "s1")
	cl := env.dialClient(t)
	cl.send(map[string]any{"type": "open_session", "sessionID": "s1"})

	cl.send(map[string]any{"type": "list_models", "sessionID": "s1", "reqId": "m1"})
	got := ext.expect("list_models")
	if got["sessionID"] != "s1" || got["reqId"] != "m1" {
		t.Fatalf("extension got %v, want list_models s1/m1", got)
	}
	ext.send(map[string]any{"type": "models", "reqId": "m1", "current": "p/a",
		"models": []map[string]any{{"provider": "p", "id": "a", "name": "A", "contextWindow": 1000, "reasoning": true}}})
	reply := cl.expect("models")
	if reply["reqId"] != "m1" || reply["current"] != "p/a" {
		t.Fatalf("clients got %v", reply)
	}

	cl.send(map[string]any{"type": "set_model", "sessionID": "s1", "reqId": "m2", "provider": "p", "modelId": "b"})
	got = ext.expect("set_model")
	if got["provider"] != "p" || got["modelId"] != "b" || got["reqId"] != "m2" {
		t.Fatalf("extension got %v, want set_model p/b m2", got)
	}
	ext.send(map[string]any{"type": "model_changed", "reqId": "m2", "provider": "p", "modelId": "b"})
	reply = cl.expect("model_changed")
	if reply["reqId"] != "m2" || reply["modelId"] != "b" {
		t.Fatalf("clients got %v", reply)
	}

	ext.send(map[string]any{"type": "error", "reqId": "m3", "error": "no credentials for provider p"})
	reply = cl.expect("error")
	if reply["reqId"] != "m3" || reply["error"] != "no credentials for provider p" {
		t.Fatalf("clients got %v", reply)
	}

	// Offline session → requester gets an error with reqId.
	cl2 := env.dialClient(t)
	cl2.send(map[string]any{"type": "list_models", "sessionID": "nope", "reqId": "m4"})
	reply = cl2.expect("error")
	if reply["reqId"] != "m4" || reply["error"] != "session not connected" {
		t.Fatalf("clients got %v", reply)
	}
}
