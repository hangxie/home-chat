package observe

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestLogLevels(t *testing.T) {
	for _, tc := range []struct {
		name string
		min  slog.Level
	}{
		{"", slog.LevelInfo}, {"INFO", slog.LevelInfo}, {"debug", slog.LevelDebug}, {"trace", Trace}, {"warn", slog.LevelWarn}, {"error", slog.LevelError},
	} {
		var out bytes.Buffer
		logger, err := NewLogger(&out, tc.name)
		if err != nil {
			t.Fatal(err)
		}
		for _, level := range []slog.Level{Trace, slog.LevelDebug, slog.LevelInfo, slog.LevelWarn, slog.LevelError} {
			if logger.Enabled(t.Context(), level) != (level >= tc.min) {
				t.Errorf("%s: unexpected filtering at %v", tc.name, level)
			}
		}
		logger.Log(t.Context(), Trace, "frame")
		if strings.Contains(out.String(), "level=TRACE") != (tc.min == Trace) {
			t.Errorf("trace label: %q", out.String())
		}
	}
	if _, err := NewLogger(&bytes.Buffer{}, "verbose"); err == nil {
		t.Fatal("invalid log level accepted")
	}
}

func TestPeerFailureDoesNotLogSecrets(t *testing.T) {
	var out bytes.Buffer
	logger, _ := NewLogger(&out, "trace")
	ctx, cancel := context.WithCancel(context.WithValue(t.Context(), loggerKey{}, logger))
	cancel()
	req := httptest.NewRequestWithContext(ctx, http.MethodGet, "https://example.invalid/private?token=secret", nil)
	req.RequestURI = ""
	req.Header.Set("Authorization", "Bearer secret")
	if _, err := Do(http.DefaultClient, req, "oidc", "userinfo"); err == nil {
		t.Fatal("expected canceled request")
	}
	logs := out.String()
	if !strings.Contains(logs, "result=canceled") || strings.Contains(logs, "secret") || strings.Contains(logs, "private") {
		t.Fatal(logs)
	}
}

func TestDebugPeerResponse(t *testing.T) {
	var out bytes.Buffer
	logger, _ := NewLogger(&out, "debug")
	ctx := StartTrace(context.WithValue(t.Context(), loggerKey{}, logger))
	peer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Request-ID") != TraceID(ctx) {
			t.Error("trace missing on peer request")
		}
		w.Write([]byte("private"))
	}))
	defer peer.Close()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, peer.URL, strings.NewReader("prompt"))
	if err != nil {
		t.Fatal(err)
	}
	resp, err := Do(peer.Client(), req, "llm", "chat")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	for _, want := range []string{"trace_id=" + TraceID(ctx), "from=server to=llm method=POST bytes=6", "from=llm to=server bytes=7", "first_byte=", "elapsed="} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("missing %q in %s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "private") || strings.Contains(out.String(), "prompt") {
		t.Fatal("logged body")
	}
}
