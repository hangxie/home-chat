package backend

import (
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"

	"github.com/hangxie/home-chat/server/internal/config"
)

func TestStreamRetries(t *testing.T) {
	var llm, tts atomic.Int32
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		switch r.URL.Path {
		case "/chat/completions":
			if llm.Add(1) == 1 {
				w.WriteHeader(503)
				return
			}
			io.WriteString(w, "data: [DONE]\n\n")
		case "/audio/speech":
			if tts.Add(1) == 1 {
				w.WriteHeader(429)
				return
			}
			io.WriteString(w, "data: {\"type\":\"speech.audio.done\"}\n\n")
		default:
			w.WriteHeader(404)
		}
	}))
	defer peer.Close()
	c := NewClient(config.Config{LLMURL: peer.URL, TTSURL: peer.URL, Voice: "test"})
	defer c.CloseIdleConnections()
	if err := c.StreamChat(t.Context(), ChatRequest{}, nil, nil); err != nil {
		t.Fatal(err)
	}
	if err := c.StreamTTS(t.Context(), TTSRequest{}, nil); err != nil {
		t.Fatal(err)
	}
	if llm.Load() != 2 || tts.Load() != 2 {
		t.Fatal("expected one retry per service")
	}
}
