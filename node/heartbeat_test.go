package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// A loom that answers the join at once and each heartbeat after `delay`
// (never, if delay < 0) — a reply held up behind a big file read.
func lateLoom(t *testing.T, delay time.Duration) *httptest.Server {
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		ctx := r.Context()
		for {
			_, b, err := ws.Read(ctx)
			if err != nil {
				return
			}
			var f []any
			if json.Unmarshal(b, &f) != nil || len(f) < 4 {
				continue
			}
			reply, _ := json.Marshal([]any{f[0], f[1], f[2], "phx_reply",
				map[string]any{"status": "ok", "response": map[string]any{"name": "t"}}})
			switch f[3] {
			case "phx_join":
				ws.Write(ctx, websocket.MessageText, reply)
			case "heartbeat":
				if delay >= 0 {
					go func() {
						time.Sleep(delay)
						ws.Write(ctx, websocket.MessageText, reply)
					}()
				}
			}
		}
	}))
}

func runFor(t *testing.T, srv *httptest.Server, d time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	c, err := dial(ctx, srv.URL, "tok", map[string]string{})
	if err != nil {
		t.Fatal(err)
	}
	return c.run(ctx, func(string, json.RawMessage) {})
}

func fastHeartbeats(t *testing.T) {
	hi, sl := heartbeatInterval, silenceLimit
	heartbeatInterval, silenceLimit = 40*time.Millisecond, 150*time.Millisecond
	t.Cleanup(func() { heartbeatInterval, silenceLimit = hi, sl })
}

// A reply that comes later than one interval but within the limit keeps the
// connection: it used to drop at the first late reply.
func TestLateHeartbeatReplyKeepsTheConnection(t *testing.T) {
	fastHeartbeats(t)
	srv := lateLoom(t, 70*time.Millisecond)
	defer srv.Close()
	if err := runFor(t, srv, 600*time.Millisecond); err != context.DeadlineExceeded {
		t.Fatalf("connection ended early: %v", err)
	}
}

// A loom that never answers is still given up, soon after the limit.
func TestSilentLoomIsGivenUp(t *testing.T) {
	fastHeartbeats(t)
	srv := lateLoom(t, -1)
	defer srv.Close()
	start := time.Now()
	err := runFor(t, srv, 2*time.Second)
	if err == nil || err == context.DeadlineExceeded {
		t.Fatalf("silent loom not given up: %v", err)
	}
	if took := time.Since(start); took > time.Second {
		t.Fatalf("took %s to give up", took)
	}
}
