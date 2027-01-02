package backend

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/hangxie/home-chat/server/internal/config"
)

func unexpectedPCM([]byte, int) error { return errors.New("unexpected PCM") }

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
	if err := c.StreamTTS(t.Context(), TTSRequest{}, unexpectedPCM); err != nil {
		t.Fatal(err)
	}
	if llm.Load() != 2 || tts.Load() != 2 {
		t.Fatal("expected one retry per service")
	}
}

func TestAdjustedSpeedRequestsRawPCM(t *testing.T) {
	want := []byte{1, 2, 3, 4}
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
			return
		}
		if _, ok := body["stream_format"]; ok || body["response_format"] != "pcm" || body["speed"] != 0.75 || body["stream"] != false {
			t.Errorf("unexpected adjusted request: %v", body)
		}
		w.Header().Set("Content-Type", "audio/pcm; rate=16000")
		w.Write(want)
	}))
	defer peer.Close()
	c := NewClient(config.Config{TTSURL: peer.URL, Voice: "test"})
	defer c.CloseIdleConnections()
	var got bytes.Buffer
	err := c.StreamTTS(t.Context(), TTSRequest{Speed: 0.75}, func(pcm []byte, rate int) error {
		if rate != 16000 {
			t.Errorf("sample rate %d", rate)
		}
		got.Write(pcm)
		return nil
	})
	if err != nil || !bytes.Equal(got.Bytes(), want) {
		t.Fatalf("got %v, error %v", got.Bytes(), err)
	}
}

func TestTTSUnexpectedContentType(t *testing.T) {
	for status, want := range map[int]int{400: 400, 200: 502} {
		peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body map[string]any
			if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["speed"] != nil || body["stream_format"] != "sse" {
				t.Errorf("expected SSE: %v", body)
			}
			w.Header().Set("Content-Type", "text/html")
			w.WriteHeader(status)
			io.WriteString(w, "<html>unexpected response</html>")
		}))
		c := NewClient(config.Config{TTSURL: peer.URL, Voice: "test"})
		err := c.StreamTTS(t.Context(), TTSRequest{Speed: 1.0000001}, unexpectedPCM)
		peer.Close()
		var got *Error
		if !errors.As(err, &got) || got.Status != want {
			t.Errorf("upstream %d: got %v, want %d", status, err, want)
		}
	}
}

func TestStreamTTSRequiresCallback(t *testing.T) {
	c := NewClient(config.Config{Voice: "test"})
	defer c.CloseIdleConnections()
	if err := c.StreamTTS(t.Context(), TTSRequest{}, nil); err == nil || err.Error() != "missing PCM callback" {
		t.Fatalf("expected missing callback error, got %v", err)
	}
}

func TestTTSNoContentAndRawMediaType(t *testing.T) {
	for _, tc := range []struct {
		name      string
		speed     float64
		status    int
		mediaType string
		body      string
		wantError string
	}{
		{"missing SSE", 0, 204, "", "", "event stream"},
		{"missing PCM", 0.75, 204, "", "", "raw PCM"},
		{"missing type", 0.75, 200, "", "binary", "raw PCM"},
		{"empty PCM", 0.75, 200, "audio/pcm", "", ""},
		{"untyped binary", 0.75, 200, "application/octet-stream", `{"error":"oops"}`, "raw PCM"},
		{"malformed type", 0.75, 200, "audio/pcm; channels", "binary", "malformed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.mediaType == "" {
					w.Header()["Content-Type"] = nil // Suppress automatic type detection.
				} else {
					w.Header().Set("Content-Type", tc.mediaType)
				}
				w.WriteHeader(tc.status)
				if tc.body != "" {
					io.WriteString(w, tc.body)
				}
			}))
			defer peer.Close()
			c := NewClient(config.Config{TTSURL: peer.URL, Voice: "test"})
			defer c.CloseIdleConnections()
			err := c.StreamTTS(t.Context(), TTSRequest{Speed: tc.speed}, unexpectedPCM)
			var got *Error
			if tc.wantError != "" {
				if !errors.As(err, &got) || got.Status != 502 || !strings.Contains(got.Message, tc.wantError) {
					t.Fatalf("expected 502, got %v", err)
				}
			} else if err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestStreamTTSRejectsInvalidSpeed(t *testing.T) {
	c := NewClient(config.Config{Voice: "test"})
	defer c.CloseIdleConnections()
	for _, speed := range []float64{0.1, 3, math.NaN()} {
		err := c.StreamTTS(t.Context(), TTSRequest{Speed: speed}, unexpectedPCM)
		if err == nil || !strings.Contains(err.Error(), "speed must be between") {
			t.Errorf("speed %g: %v", speed, err)
		}
	}
}

func TestStreamTTSRejectsMultichannelAudio(t *testing.T) {
	for _, tc := range []struct {
		name      string
		speed     float64
		mediaType string
		channels  string
	}{
		{"stereo PCM", 0.75, "audio/pcm", "2"},
		{"stereo SSE", 1, "text/event-stream", "2"},
		{"conflicting metadata", 0.75, "audio/pcm; channels=2", "1"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", tc.mediaType)
				w.Header().Set("X-Audio-Channels", tc.channels)
				w.Write([]byte{1, 2, 3, 4})
			}))
			defer peer.Close()
			c := NewClient(config.Config{Voice: "test", TTSURL: peer.URL})
			defer c.CloseIdleConnections()
			err := c.StreamTTS(t.Context(), TTSRequest{Speed: tc.speed}, unexpectedPCM)
			var got *Error
			if !errors.As(err, &got) || got.Status != 502 || !strings.Contains(got.Message, "mono") {
				t.Fatalf("expected mono error, got %v", err)
			}
		})
	}
}

func TestTTSSpeechDeltaFormat(t *testing.T) {
	const (
		mono   = `{"type":"speech.audio.delta","sample_rate":16000,"channels":1,"audio":"AQI="}`
		plain  = `{"type":"speech.audio.delta","audio":"AQI="}`
		stereo = `{"type":"speech.audio.delta","sample_rate":16000,"channels":2,"audio":"AQIDBA=="}`
	)
	for _, tc := range []struct {
		name      string
		header    string
		events    []string
		wantRates []int
		wantError string
	}{
		{"native rate", "", []string{mono, plain}, []int{16000, 16000}, ""},
		{"delta overrides header", "24000", []string{mono}, []int{16000}, ""},
		{"header fallback", "22050", []string{plain}, []int{22050}, ""},
		{"default", "", []string{plain}, []int{24000}, ""},
		{"stereo", "", []string{stereo}, nil, "expected mono PCM audio"},
		{"later stereo", "", []string{mono, stereo}, []int{16000}, "expected mono PCM audio"},
		{"changed rate", "", []string{plain, mono}, []int{24000}, "TTS sample rate changed mid-stream"},
		{"invalid rate", "", []string{`{"type":"speech.audio.delta","sample_rate":0,"audio":"AQI="}`}, nil, "invalid TTS sample rate"},
		{"malformed metadata", "", []string{`{"type":"speech.audio.delta","channels":"two","audio":"AQI="}`}, nil, "invalid TTS audio delta"},
		{"quoted rate", "", []string{`{"type":"speech.audio.delta","sample_rate":"16000","audio":"AQI="}`}, nil, "invalid TTS audio delta"},
		{"invalid JSON", "", []string{`{"type":`}, nil, "invalid TTS stream event"},
		{"unrelated metadata", "", []string{`{"type":"progress","channels":["left","right"],"sample_rate":"auto","audio":{}}`, mono}, []int{16000}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				if tc.header != "" {
					w.Header().Set("X-Audio-Sample-Rate", tc.header)
				}
				for _, event := range tc.events {
					io.WriteString(w, "data: "+event+"\n\n")
				}
				io.WriteString(w, "data: {\"type\":\"speech.audio.done\"}\n\n")
			}))
			defer peer.Close()
			c := NewClient(config.Config{Voice: "test", TTSURL: peer.URL})
			defer c.CloseIdleConnections()
			var rates []int
			err := c.StreamTTS(t.Context(), TTSRequest{}, func(pcm []byte, rate int) error {
				rates = append(rates, rate)
				return nil
			})
			if !slices.Equal(rates, tc.wantRates) {
				t.Errorf("delivered rates %v, want %v", rates, tc.wantRates)
			}
			var got *Error
			if tc.wantError == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if !errors.As(err, &got) || got.Status != 502 || got.Message != tc.wantError {
				t.Fatalf("want 502 with message %q, got %v", tc.wantError, err)
			}
		})
	}
}

func TestTTSMultilineEvents(t *testing.T) {
	for name, sep := range map[string]string{"LF": "\n", "CRLF": "\r\n", "CR": "\r"} {
		t.Run(name, func(t *testing.T) {
			peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				io.WriteString(w, strings.Join([]string{
					"event: progress",
					`data: {"type":"progress",`,
					": heartbeat",
					`data: "percent":50}`,
					"",
					"event: speech.audio.delta",
					`data: {"type":"speech.audio.delta",`,
					`data:"sample_rate":16000,"channels":1,`,
					`data: "audio":"AQI="}`,
					"",
					"event: speech.audio.done",
					`data: {"type":"speech.audio.done"}`,
					"", "",
				}, sep))
			}))
			defer peer.Close()
			c := NewClient(config.Config{Voice: "test", TTSURL: peer.URL})
			defer c.CloseIdleConnections()
			var got bytes.Buffer
			err := c.StreamTTS(t.Context(), TTSRequest{}, func(pcm []byte, rate int) error {
				if rate != 16000 {
					t.Errorf("sample rate %d", rate)
				}
				got.Write(pcm)
				return nil
			})
			if err != nil || !bytes.Equal(got.Bytes(), []byte{1, 2}) {
				t.Fatalf("audio %v, error %v", got.Bytes(), err)
			}
		})
	}
}

func TestChatMultilineEvents(t *testing.T) {
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, "\ufeffdata: {\"choices\":[\r: comment\rdata: {\"delta\":{\"content\":\"hello\"}}]}\r\r")
		io.WriteString(w, "data: {\"usage\":\r\ndata: {\"prompt_tokens\":42}}\r\n\r\ndata: [DONE]\r\n\r\n")
	}))
	defer peer.Close()
	c := NewClient(config.Config{LLMURL: peer.URL, LLMModel: "test"})
	defer c.CloseIdleConnections()
	var text strings.Builder
	var tokens int
	err := c.StreamChat(t.Context(), ChatRequest{}, func(s string) error { text.WriteString(s); return nil }, func(u TokenUsage) { tokens = u.PromptTokens })
	if err != nil || text.String() != "hello" || tokens != 42 {
		t.Fatalf("text %q, tokens %d, err %v", text.String(), tokens, err)
	}
}

func TestTTSLeadingBOM(t *testing.T) {
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, "\ufeffdata: {\"type\":\"speech.audio.delta\",\"audio\":\"AQI=\"}\n\nevent: speech.audio.done\ndata: {\"type\":\"speech.audio.done\"}\n\n")
	}))
	defer peer.Close()
	c := NewClient(config.Config{TTSURL: peer.URL, Voice: "test"})
	defer c.CloseIdleConnections()
	var got bytes.Buffer
	err := c.StreamTTS(t.Context(), TTSRequest{}, func(b []byte, _ int) error { got.Write(b); return nil })
	if err != nil || !bytes.Equal(got.Bytes(), []byte{1, 2}) {
		t.Fatalf("audio %v, err %v", got.Bytes(), err)
	}
}

func TestChatRejectsIncompleteOrMalformedEvents(t *testing.T) {
	const (
		first      = `data: {"choices":[{"delta":{"content":"first"}}]}`
		second     = `data: {"choices":[{"delta":{"content":"second"}}]}`
		done       = "data: [DONE]"
		invalid    = "invalid LLM stream event"
		unfinished = "stream ended before [DONE]"
	)
	for _, tc := range []struct{ name, body, wantText, wantError string }{
		{"unterminated done", first + "\n\n" + done, "first", unfinished},
		{"null event", "data: null\n\n" + done + "\n\n", "", invalid},
		{"joined deltas", first + "\n" + second + "\n\n" + done + "\n\n", "", invalid},
		{"joined deltas and done", first + "\n" + second + "\n" + done + "\n\n", "", invalid},
		{"no complete event", first + "\n" + second + "\n" + done + "\n", "", unfinished},
		{"malformed after text", first + "\n\ndata: {\n\n" + done + "\n\n", "first", invalid},
	} {
		t.Run(tc.name, func(t *testing.T) {
			peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				io.WriteString(w, tc.body)
			}))
			defer peer.Close()
			c := NewClient(config.Config{LLMURL: peer.URL, LLMModel: "test"})
			defer c.CloseIdleConnections()
			var text strings.Builder
			err := c.StreamChat(t.Context(), ChatRequest{}, func(s string) error { text.WriteString(s); return nil }, nil)
			var got *Error
			if !errors.As(err, &got) || got.Service != "LLM" || got.Message != tc.wantError || text.String() != tc.wantText {
				t.Fatalf("got text %q, error %v, want %q and %q", text.String(), err, tc.wantText, tc.wantError)
			}
		})
	}
}
