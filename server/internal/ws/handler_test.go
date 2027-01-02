package ws

import (
	"context"
	"fmt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/turn"
)

func TestReferenceIsLocalToSocket(t *testing.T) {
	var s session
	for _, ref := range []string{"file:///clip", "http://example.org/test.wav", "data:audio/wav;base64,AAAA"} {
		if s.resolveReference(&turn.TTSOverrides{RefAudio: ref}) == nil {
			t.Fatal("accepted invalid reference")
		}
	}
	clip := turn.TTSOverrides{RefAudio: "data:application/octet-stream;base64,T2dn\r\nUw=="}
	if err := s.resolveReference(&clip); err != nil {
		t.Fatal(err)
	}
	if clip.RefAudio != "data:audio/ogg;base64,T2dnUw==" {
		t.Fatal("noncanonical clip")
	}
	reuse := turn.TTSOverrides{ReuseRefAudio: true}
	if err := s.resolveReference(&reuse); err != nil || reuse.RefAudio != clip.RefAudio {
		t.Fatal("failed reuse")
	}
	if err := s.resolveReference(&turn.TTSOverrides{}); err != nil {
		t.Fatal(err)
	}
	if s.resolveReference(&turn.TTSOverrides{ReuseRefAudio: true}) == nil {
		t.Fatal("stale reference")
	}
}

type blockedBackend struct {
	turn.Backend
	started, stopped chan struct{}
}

func (b *blockedBackend) Summarize(ctx context.Context, _ []backend.Message, _ string) (string, error) {
	close(b.started)
	<-ctx.Done()
	close(b.stopped)
	return "", ctx.Err()
}
func TestCompactionLimitAndShutdown(t *testing.T) {
	b := &blockedBackend{started: make(chan struct{}), stopped: make(chan struct{})}
	cfg := config.Config{LLMModel: "test"}
	h := NewHandler(cfg, turn.NewOrchestrator(cfg, b))
	server := httptest.NewServer(h)
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(server.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	msg := ClientMessage{Type: "compact", ReqID: "1"}
	for range config.KeepMessages + 2 {
		msg.History = append(msg.History, backend.Message{Role: "user", Content: "test"})
	}
	if err := wsjson.Write(ctx, conn, msg); err != nil {
		t.Fatal(err)
	}
	select {
	case <-b.started:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	msg.ReqID = "2"
	if err := wsjson.Write(ctx, conn, msg); err != nil {
		t.Fatal(err)
	}
	var event map[string]any
	if err := wsjson.Read(ctx, conn, &event); err != nil || event["type"] != "compact.error" || event["req_id"] != "2" {
		t.Fatalf("%v %v", event, err)
	}
	if err := h.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case <-b.stopped:
	default:
		t.Fatal("backend still running")
	}
	if _, _, err := conn.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatal("socket not closed")
	}
}

type drainingBackend struct {
	turn.Backend
	started, release, stopped chan struct{}
}

func (b *drainingBackend) StreamChat(ctx context.Context, _ backend.ChatRequest, delta func(string) error, _ func(backend.TokenUsage)) error {
	close(b.started)
	defer close(b.stopped)
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-b.release:
		return delta("finished")
	}
}

func (b *drainingBackend) StreamTTS(context.Context, backend.TTSRequest, func([]byte, int) error) error {
	return nil
}

func TestShutdownDrainsActiveTurn(t *testing.T) {
	for _, mode := range []string{"finish", "force", "barge-in"} {
		b := &drainingBackend{started: make(chan struct{}), release: make(chan struct{}), stopped: make(chan struct{})}
		cfg := config.Config{LLMModel: "test"}
		h := NewHandler(cfg, turn.NewOrchestrator(cfg, b))
		server := httptest.NewServer(h)
		defer server.Close()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(server.URL, "http"), nil)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.CloseNow()
		if err := wsjson.Write(ctx, conn, ClientMessage{Type: "turn.start", TurnID: 1, Text: "test"}); err != nil {
			t.Fatal(err)
		}
		select {
		case <-b.started:
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		}
		drain, stop := context.WithCancel(ctx)
		defer stop()
		done := make(chan error, 1)
		go func() { done <- h.Shutdown(drain) }()
		<-h.draining
		select {
		case <-b.stopped:
			t.Fatal("turn aborted before deadline")
		case <-time.After(20 * time.Millisecond):
		}
		if mode == "barge-in" {
			if err := wsjson.Write(ctx, conn, ClientMessage{Type: "turn.start", TurnID: 2, Text: "next"}); err != nil {
				t.Fatal(err)
			}
			for {
				var event map[string]any
				if err := wsjson.Read(ctx, conn, &event); err != nil {
					t.Fatal(err)
				}
				if event["turn_id"] == float64(2) {
					if event["type"] != "error" || event["stage"] != "protocol" {
						t.Fatal(event)
					}
					break
				}
			}
			if err := wsjson.Write(ctx, conn, ClientMessage{Type: "turn.cancel", TurnID: 1}); err != nil {
				t.Fatal(err)
			}
			if err := <-done; err != nil {
				t.Fatal(err)
			}
			continue
		}
		if mode == "force" {
			stop()
			select {
			case <-b.stopped:
			case <-ctx.Done():
				t.Fatal("turn did not cancel")
			}
			<-done
			continue
		}
		close(b.release)
		for {
			var event map[string]any
			if err := wsjson.Read(ctx, conn, &event); err != nil {
				t.Fatal(err)
			}
			if event["type"] == "done" {
				break
			}
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func TestInvalidSpeedRejectedAtTurnStart(t *testing.T) {
	server := httptest.NewServer(NewHandler(config.Config{}, nil))
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(server.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	for _, v := range []float64{-1, 0.1, 2.1} {
		msg := map[string]any{"type": "turn.start", "turn_id": 1, "expect_audio": true, "tts": map[string]any{"speed": v}}
		if err := wsjson.Write(ctx, conn, msg); err != nil {
			t.Fatal(err)
		}
		// A deferred check would let the pong arrive first while waiting for audio.
		if err := wsjson.Write(ctx, conn, ClientMessage{Type: "ping"}); err != nil {
			t.Fatal(err)
		}
		var event map[string]any
		if err := wsjson.Read(ctx, conn, &event); err != nil || event["type"] != "error" || event["stage"] != "protocol" || !strings.Contains(fmt.Sprint(event["message"]), "speed") {
			t.Fatalf("speed %g: %v %v", v, event, err)
		}
		var pong map[string]any
		if err := wsjson.Read(ctx, conn, &pong); err != nil || pong["type"] != "pong" {
			t.Fatalf("expected pong, got %v %v", pong, err)
		}
	}
}
