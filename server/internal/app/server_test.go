package app

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/hangxie/home-chat/server/internal/auth"
	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
	"github.com/hangxie/home-chat/server/internal/turn"
)

func startFakeBackends(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/models", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"data": []map[string]string{{"id": "qwen-test"}},
		})
	})
	mux.HandleFunc("GET /v1/audio/voices", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"voices": []string{"anna", "ben"},
		})
	})
	mux.HandleFunc("POST /v1/audio/transcriptions", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]string{
			"text":     "Hello there",
			"language": "english",
		})
	})
	mux.HandleFunc("POST /v1/chat/completions", func(w http.ResponseWriter, r *http.Request) {
		var req map[string]any
		_ = json.NewDecoder(r.Body).Decode(&req)
		if stream, _ := req["stream"].(bool); !stream {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{
					"message": map[string]string{"content": "Summary of earlier turns."},
				}},
			})
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		deltas := []string{"Hello back! ", "How can I help?"}
		for _, d := range deltas {
			line, _ := json.Marshal(map[string]any{
				"choices": []map[string]any{{"delta": map[string]string{"content": d}}},
			})
			fmt.Fprintf(w, "data: %s\n\n", line)
			if flusher != nil {
				flusher.Flush()
			}
		}
		usageLine, _ := json.Marshal(map[string]any{
			"choices": []any{},
			"usage": map[string]any{
				"prompt_tokens":         42,
				"completion_tokens":     8,
				"prompt_tokens_details": map[string]int{"cached_tokens": 20},
			},
		})
		fmt.Fprintf(w, "data: %s\n\ndata: [DONE]\n\n", usageLine)
		if flusher != nil {
			flusher.Flush()
		}
	})
	mux.HandleFunc("POST /v1/audio/speech", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["speed"] != nil || body["stream_format"] != "sse" {
			http.Error(w, "expected normal-speed SSE", 400)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		pcm := make([]byte, 3200) // 100 ms of 16 kHz 16-bit mono PCM
		delta, _ := json.Marshal(map[string]any{
			"type":        "speech.audio.delta",
			"sample_rate": 16000,
			"channels":    1,
			"audio":       base64.StdEncoding.EncodeToString(pcm),
		})
		fmt.Fprintf(w, "event: speech.audio.delta\ndata: %s\n\n", delta)
		fmt.Fprintf(w, "event: speech.audio.done\ndata: {\"type\":\"speech.audio.done\"}\n\n")
		if flusher != nil {
			flusher.Flush()
		}
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func makeMinimalWAV() []byte {
	// 44-byte RIFF/WAVE header + 1600 bytes of silence (50 ms at 16 kHz mono 16-bit).
	dataLen := 1600
	buf := bytes.NewBuffer(make([]byte, 0, 44+dataLen))
	buf.WriteString("RIFF")
	_ = binary.Write(buf, binary.LittleEndian, uint32(36+dataLen))
	buf.WriteString("WAVEfmt ")
	_ = binary.Write(buf, binary.LittleEndian, uint32(16))
	_ = binary.Write(buf, binary.LittleEndian, uint16(1))
	_ = binary.Write(buf, binary.LittleEndian, uint16(1))
	_ = binary.Write(buf, binary.LittleEndian, uint32(16000))
	_ = binary.Write(buf, binary.LittleEndian, uint32(32000))
	_ = binary.Write(buf, binary.LittleEndian, uint16(2))
	_ = binary.Write(buf, binary.LittleEndian, uint16(16))
	buf.WriteString("data")
	_ = binary.Write(buf, binary.LittleEndian, uint32(dataLen))
	buf.Write(make([]byte, dataLen))
	return buf.Bytes()
}

func TestRESTEndpointsAndNoBackendRelays(t *testing.T) {
	backends := startFakeBackends(t)
	cfg := config.Config{
		STTURL:        backends.URL + "/v1",
		LLMURL:        backends.URL + "/v1",
		TTSURL:        backends.URL + "/v1",
		Voice:         "anna",
		LLMMaxTokens:  512,
		ContextTokens: 16384,
		SessionSecret: "test-secret",
	}
	authMgr, err := auth.NewManager(cfg, nil)
	if err != nil {
		t.Fatalf("authMgr: %v", err)
	}
	srv := httptest.NewServer(New(cfg, authMgr, backend.NewClient(cfg)))
	defer srv.Close()

	// Embedded Web UI loads at /.
	resp, err := http.Get(srv.URL + "/")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET / failed: err=%v status=%v", err, resp)
	}
	_ = resp.Body.Close()

	// /api/config returns public defaults.
	resp, err = http.Get(srv.URL + "/api/config")
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/config failed: err=%v", err)
	}
	_ = resp.Body.Close()

	// /api/voices & /api/models work.
	for _, p := range []string{"/api/voices", "/api/models"} {
		r, err := http.Get(srv.URL + p)
		if err != nil || r.StatusCode != http.StatusOK {
			t.Fatalf("GET %s failed: err=%v", p, err)
		}
		_ = r.Body.Close()
	}

	// Backend proxy paths (/tts/, /stt/, /llm/) must NOT be exposed.
	for _, p := range []string{"/tts/", "/stt/", "/llm/", "/tts/v1/models", "/stt/v1/models"} {
		r, err := http.Get(srv.URL + p)
		if err != nil {
			t.Fatalf("GET %s error: %v", p, err)
		}
		_ = r.Body.Close()
		if r.StatusCode != http.StatusNotFound {
			t.Fatalf("expected 404 for %s, got %d", p, r.StatusCode)
		}
	}
}

// WebSocket handlers can still be closing when the test inspects the logs.
type logBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *logBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}
func (b *logBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestWebSocketVoiceTurnPCMOpusAndCompact(t *testing.T) {
	var logs logBuffer
	logger, err := observe.NewLogger(&logs, "trace")
	if err != nil {
		t.Fatal(err)
	}
	previous := slog.Default()
	slog.SetDefault(logger)
	defer slog.SetDefault(previous)
	backends := startFakeBackends(t)
	ffmpegPath, _ := exec.LookPath("ffmpeg")
	cfg := config.Config{
		STTURL:        backends.URL + "/v1",
		LLMURL:        backends.URL + "/v1",
		TTSURL:        backends.URL + "/v1",
		Voice:         "anna",
		LLMMaxTokens:  512,
		ContextTokens: 16384,
		SessionSecret: "test-secret",
		FFmpegPath:    ffmpegPath,
	}
	authMgr, err := auth.NewManager(cfg, nil)
	if err != nil {
		t.Fatalf("authMgr: %v", err)
	}
	handler := New(cfg, authMgr, backend.NewClient(cfg))
	wsEnded := make(chan struct{})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		handler.ServeHTTP(w, r)
		if r.URL.Path == "/api/ws" {
			close(wsEnded)
		}
	}))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/api/ws?token=secret-query"
	conn, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("ws dial: %v", err)
	}
	defer conn.CloseNow()

	traces := map[uint32]string{}
	runVoiceTurn := func(turnID uint32, codec string, speed float64) (string, int, []byte) {
		t.Helper()
		startMsg, _ := json.Marshal(map[string]any{
			"type":         "turn.start",
			"turn_id":      turnID,
			"expect_audio": true,
			"audio_format": "wav",
			"codec":        codec,
			"tts":          map[string]any{"speed": speed},
			"voice":        "anna",
		})
		if err := conn.Write(ctx, websocket.MessageText, startMsg); err != nil {
			t.Fatalf("write turn.start: %v", err)
		}
		wav := makeMinimalWAV()
		frame := make([]byte, 4+len(wav))
		binary.BigEndian.PutUint32(frame[0:4], turnID)
		copy(frame[4:], wav)
		if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
			t.Fatalf("write binary audio: %v", err)
		}
		endMsg, _ := json.Marshal(map[string]any{"type": "turn.audio_end", "turn_id": turnID})
		if err := conn.Write(ctx, websocket.MessageText, endMsg); err != nil {
			t.Fatalf("write audio_end: %v", err)
		}

		var gotTranscript, gotMeta bool
		var gotUser bool
		var reply strings.Builder
		var audioBuf bytes.Buffer
		var audioFrames int

		for {
			msgType, data, err := conn.Read(ctx)
			if err != nil {
				t.Fatalf("ws read: %v", err)
			}
			if msgType == websocket.MessageBinary {
				if len(data) < 8 {
					t.Fatalf("short binary frame: %d", len(data))
				}
				gotTurnID := binary.BigEndian.Uint32(data[0:4])
				if gotTurnID != turnID {
					t.Fatalf("binary turn_id=%d want %d", gotTurnID, turnID)
				}
				if len(data) > 8 {
					audioFrames++
					audioBuf.Write(data[8:])
				}
				continue
			}
			var ev map[string]any
			if err := json.Unmarshal(data, &ev); err != nil {
				t.Fatalf("unmarshal event: %v", err)
			}
			id, _ := ev["trace_id"].(string)
			if id == "" || (traces[turnID] != "" && traces[turnID] != id) {
				t.Fatalf("missing or inconsistent trace_id on %v", ev["type"])
			}
			traces[turnID] = id
			switch ev["type"] {
			case "audio_meta":
				if ev["sample_rate"] != float64(16000) {
					t.Fatalf("unexpected sample rate %v", ev["sample_rate"])
				}
				gotMeta = true
			case "transcript":
				gotTranscript = true
			case "user":
				gotUser = true
			case "text":
				reply.WriteString(ev["delta"].(string))
			case "error":
				t.Fatalf("unexpected error event: %+v", ev)
			case "done":
				if !gotMeta {
					t.Fatal("missing audio metadata")
				}
				if !gotTranscript || !gotUser {
					t.Fatalf("missing transcript=%v or user=%v", gotTranscript, gotUser)
				}
				return reply.String(), audioFrames, audioBuf.Bytes()
			}
		}
	}

	// 1. PCM turn
	reply, frames, pcmData := runVoiceTurn(1, "pcm", 0)
	if reply != "Hello back! How can I help?" {
		t.Fatalf("pcm reply = %q", reply)
	}
	if frames == 0 || len(pcmData) == 0 {
		t.Fatalf("expected PCM audio frames, got frames=%d bytes=%d", frames, len(pcmData))
	}

	// 2. Opus turn (when ffmpeg is installed)
	if cfg.FFmpegAvailable() {
		reply, frames, opusData := runVoiceTurn(2, "opus", 0.8)
		if reply != "Hello back! How can I help?" {
			t.Fatalf("opus reply = %q", reply)
		}
		if frames == 0 || !bytes.Contains(opusData, []byte("OggS")) || !bytes.Contains(opusData, []byte("OpusHead")) {
			t.Fatalf("expected Ogg Opus frames, got frames=%d bytes=%d", frames, len(opusData))
		}
	}

	// 3. Adjusted PCM turn
	if cfg.FFmpegAvailable() {
		_, _, slow := runVoiceTurn(3, "pcm", 0.5)
		if len(slow) <= len(pcmData) {
			t.Fatalf("slowed PCM %d bytes, original %d", len(slow), len(pcmData))
		}
	}

	// 4. Compaction over WebSocket
	compactMsg, _ := json.Marshal(map[string]any{
		"type":   "compact",
		"req_id": "c-1",
		"history": []map[string]string{
			{"role": "user", "content": "u1"},
			{"role": "assistant", "content": "a1"},
			{"role": "user", "content": "u2"},
			{"role": "assistant", "content": "a2"},
			{"role": "user", "content": "u3"},
			{"role": "assistant", "content": "a3"},
		},
	})
	if err := conn.Write(ctx, websocket.MessageText, compactMsg); err != nil {
		t.Fatalf("write compact: %v", err)
	}
	_, data, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("read compact.done: %v", err)
	}
	var cEv map[string]any
	_ = json.Unmarshal(data, &cEv)
	if cEv["type"] != "compact.done" || cEv["req_id"] != "c-1" || cEv["summary"] != "Summary of earlier turns." {
		t.Fatalf("unexpected compact response: %+v", cEv)
	}

	if cEv["trace_id"] == nil || cEv["trace_id"] == traces[1] || traces[1] == traces[2] {
		t.Fatal("each operation must have its own trace")
	}
	var turnLog strings.Builder
	for _, line := range strings.Split(logs.String(), "\n") {
		if strings.Contains(line, "trace_id="+traces[1]+" ") {
			turnLog.WriteString(line + "\n")
		}
	}
	for _, field := range []string{
		"server -> STT request", "STT -> server response body",
		"server -> LLM request", "LLM -> server response body",
		"server -> TTS request", "TTS -> server response body",
		"from=client to=server", "from=server to=client", "from=server to=stt", "from=stt to=server",
		"from=server to=llm", "from=llm to=server", "from=server to=tts", "from=tts to=server",
		"first_byte=", "round_trip=", "client_request_bytes=", "client_response_bytes=", "stt.calls=1", "llm.received_bytes=", "tts.sent_bytes=",
	} {
		if !strings.Contains(turnLog.String(), field) {
			t.Errorf("missing %s from first trace", field)
		}
	}
	resp, err := http.Get(srv.URL + "/metrics")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	metrics, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("metrics: %d %v", resp.StatusCode, err)
	}
	for _, want := range []string{
		"vchat_websocket_connections 1",
		"vchat_turns_total{result=\"completed\"}",
		"vchat_first_audio_seconds_count",
		"vchat_turn_duration_seconds_count",
		"vchat_peer_requests_total{operation=\"transcribe\",peer=\"stt\",result=\"ok\"}",
		"vchat_audio_bytes_total{direction=\"out\"}",
	} {
		if !bytes.Contains(metrics, []byte(want)) {
			t.Errorf("missing metric %s", want)
		}
	}
	for _, want := range []string{
		"request_id=",
		"turn_id=1",
		"peer=stt operation=transcribe",
		"peer=llm operation=chat",
		"peer=tts operation=speech",
		"peer=llm operation=summarize",
		"level=TRACE",
		"received client audio",
		"sent client audio",
		"result=completed",
	} {
		if !strings.Contains(logs.String(), want) {
			t.Errorf("missing log %s", want)
		}
	}
	_ = conn.CloseNow()
	select {
	case <-wsEnded:
	case <-ctx.Done():
		t.Fatal("WebSocket did not close")
	}
	if strings.Contains(logs.String(), "route=\"GET /api/ws\" status=200") {
		t.Error("logged an HTTP response after WebSocket upgrade")
	}
	if !strings.Contains(logs.String(), "operation=compact result=completed") {
		t.Error("missing compact summary")
	}
	for _, secret := range []string{"secret-query", "Hello there", "Hello back", "Summary of earlier turns.", "test-secret"} {
		if strings.Contains(logs.String(), secret) || bytes.Contains(metrics, []byte(secret)) {
			t.Errorf("leaked private value %q", secret)
		}
	}
}

func TestPublicProbesWithAuthentication(t *testing.T) {
	cfg := config.Config{OIDCIssuer: "https://example.invalid", OIDCAudience: "api", SessionSecret: "test"}
	mgr, err := auth.NewManager(cfg, nil)
	if err != nil {
		t.Fatal(err)
	}
	srv := New(cfg, mgr, nil)
	for _, path := range []string{"/health", "/metrics"} {
		w := httptest.NewRecorder()
		srv.ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
		if w.Code != http.StatusOK {
			t.Fatalf("%s status %d", path, w.Code)
		}
		if path == "/health" {
			var body map[string]string
			if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil || body["status"] != "ok" || body["version"] != config.Version {
				t.Fatalf("health: %s", w.Body)
			}
		} else if !strings.Contains(w.Body.String(), "vchat_active_turns") {
			t.Fatal("missing metrics")
		} else if !strings.Contains(w.Body.String(), `vchat_build_info{version="`+config.Version+`"} 1`) {
			t.Fatal("missing server version metric")
		}
	}
}

func TestTranscribeRejectsUnknownMultipart(t *testing.T) {
	var body bytes.Buffer
	w := multipart.NewWriter(&body)
	file, err := w.CreateFormFile("file", "clip.wav")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = file.Write([]byte("invalid"))
	_ = w.Close()
	req := httptest.NewRequest("POST", "/api/transcribe", &body)
	req.Header.Set("Content-Type", w.FormDataContentType())
	rec := httptest.NewRecorder()
	new(Server).handleTranscribe(rec, req)
	if rec.Code != 400 {
		t.Fatal(rec.Code)
	}
}

func TestConfigAudienceScope(t *testing.T) {
	for _, aud := range []string{"", "123456"} {
		s := Server{cfg: config.Config{OIDCAudience: aud}}
		w := httptest.NewRecorder()
		s.handleConfig(w, nil)
		if strings.Contains(w.Body.String(), "urn:zitadel:iam:org:project:id:"+aud+":aud") != (aud != "") {
			t.Fatal(w.Body.String())
		}
	}
}

func TestAdjustedTurnWithoutFFmpeg(t *testing.T) {
	backends := startFakeBackends(t)
	var calls atomic.Int32
	tts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["speed"] != 0.75 || body["stream"] != false || body["stream_format"] != nil {
			t.Errorf("unexpected fallback request: %v", body)
		}
		w.Header().Set("Content-Type", "audio/pcm")
		w.Header().Set("X-Audio-Sample-Rate", "16000")
		w.Header().Set("X-Audio-Channels", "1")
		if calls.Add(1) > 1 {
			w.Write([]byte{1, 2})
		}
	}))
	defer tts.Close()
	cfg := config.Config{LLMURL: backends.URL + "/v1", TTSURL: tts.URL, Voice: "anna", LLMModel: "test"}
	client := backend.NewClient(cfg)
	defer client.CloseIdleConnections()
	req := turn.Request{TurnID: 1, Text: "hello", Codec: "opus", TTS: turn.TTSOverrides{Speed: 0.75}}
	var got bytes.Buffer
	var metaCount int
	turn.NewOrchestrator(cfg, client).RunTurn(t.Context(), req, func(event map[string]any) error {
		if event["type"] == "error" {
			t.Errorf("turn failed: %v", event)
		}
		if event["type"] == "audio_meta" {
			metaCount++
			if event["sample_rate"] != 16000 || event["codec"] != "pcm" || event["index"] != uint16(1) {
				t.Errorf("metadata: %v", event)
			}
		}
		return nil
	}, func(frame turn.AudioFrame) error {
		got.Write(frame.Data)
		return nil
	})
	if calls.Load() != 2 || metaCount != 1 || !bytes.Equal(got.Bytes(), []byte{1, 2}) {
		t.Fatalf("calls=%d metadata=%d audio=%v", calls.Load(), metaCount, got.Bytes())
	}
}
