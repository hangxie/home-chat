package observe

import (
	"context"
	"crypto/rand"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const Trace = slog.LevelDebug - 4

func NewLogger(w io.Writer, name string) (*slog.Logger, error) {
	var level slog.Level
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "trace":
		level = Trace
	case "debug":
		level = slog.LevelDebug
	case "info", "":
		level = slog.LevelInfo
	case "warn":
		level = slog.LevelWarn
	case "error":
		level = slog.LevelError
	default:
		return nil, errors.New("invalid log level (choose trace, debug, info, warn or error)")
	}
	return slog.New(slog.NewTextHandler(w, &slog.HandlerOptions{
		Level: level,
		ReplaceAttr: func(_ []string, a slog.Attr) slog.Attr {
			if a.Key == slog.LevelKey && a.Value.Any() == Trace {
				return slog.String(slog.LevelKey, "TRACE")
			}
			return a
		},
	})), nil
}

type loggerKey struct{}

func Logger(ctx context.Context) *slog.Logger {
	if l, ok := ctx.Value(loggerKey{}).(*slog.Logger); ok {
		return l
	}
	return slog.Default()
}

func With(ctx context.Context, args ...any) context.Context {
	return context.WithValue(ctx, loggerKey{}, Logger(ctx).With(args...))
}

type traceKey struct{}

// One operation can overlap LLM streaming with several TTS requests.
// Accumulate peer totals only at trace level, without retaining any payloads.
type trace struct {
	id    string
	mu    sync.Mutex
	peers map[string]*peerTotals
}

type peerTotals struct {
	calls          int
	sent, received int64
	elapsed        time.Duration
}

func StartTrace(ctx context.Context) context.Context {
	t := &trace{id: rand.Text()}
	if Logger(ctx).Enabled(ctx, Trace) {
		t.peers = make(map[string]*peerTotals)
	}
	return context.WithValue(With(ctx, "trace_id", t.id), traceKey{}, t)
}

func TraceID(ctx context.Context) string {
	if t, ok := ctx.Value(traceKey{}).(*trace); ok {
		return t.id
	}
	return ""
}

func (t *trace) record(peer string, sent, received int64, elapsed time.Duration) {
	if t == nil || t.peers == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	p := t.peers[peer]
	if p == nil {
		p = &peerTotals{}
		t.peers[peer] = p
	}
	p.calls++
	p.sent += sent
	p.received += received
	p.elapsed += elapsed
}

func TraceSummary(ctx context.Context, attrs ...any) {
	t, _ := ctx.Value(traceKey{}).(*trace)
	if t == nil || t.peers == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	for _, peer := range []string{"stt", "llm", "tts", "oidc"} {
		if p := t.peers[peer]; p != nil {
			attrs = append(attrs, slog.Group(peer, "calls", p.calls, "sent_bytes", p.sent, "received_bytes", p.received, "elapsed", p.elapsed))
		}
	}
	Logger(ctx).Log(ctx, Trace, "round trip", attrs...)
}

var requestID atomic.Uint64

type responseWriter struct {
	http.ResponseWriter
	status int
	bytes  int
}

func (w *responseWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }
func (w *responseWriter) Write(p []byte) (int, error) {
	n, err := w.ResponseWriter.Write(p)
	w.bytes += n
	return n, err
}
func (w *responseWriter) WriteHeader(status int) {
	w.status = status
	w.ResponseWriter.WriteHeader(status)
}

// Serve logs registered route patterns, never raw paths, query strings or headers.
func Serve(next http.Handler, w http.ResponseWriter, r *http.Request, websocketRoute bool) {
	ctx := With(r.Context(), "request_id", requestID.Add(1))
	if !websocketRoute {
		ctx = StartTrace(ctx)
		w.Header().Set("X-Request-ID", TraceID(ctx))
	}
	r = r.WithContext(ctx)
	Logger(ctx).Debug("received request", "from", "client", "to", "server", "bytes", r.ContentLength)
	start := time.Now()
	rw := &responseWriter{ResponseWriter: w, status: http.StatusOK}
	next.ServeHTTP(rw, r)
	level := slog.LevelDebug
	if rw.status >= 400 {
		level = slog.LevelWarn
	}
	if rw.status != http.StatusSwitchingProtocols {
		TraceSummary(ctx, "route", r.Pattern, "client_request_bytes", r.ContentLength, "client_response_bytes", rw.bytes, "elapsed", time.Since(start))
		Logger(ctx).Log(ctx, level, "sent response", "from", "server", "to", "client", "route", r.Pattern, "status", rw.status, "bytes", rw.bytes, "elapsed", time.Since(start))
	}
}

// Do records each HTTP attempt. Only use fixed peer and operation names here.
// URLs, raw errors, headers and bodies may contain credentials or conversation data.
func Do(client *http.Client, req *http.Request, peer, operation string) (*http.Response, error) {
	ctx := req.Context()
	log := Logger(ctx).With("peer", peer, "operation", operation)
	if id := TraceID(ctx); id != "" {
		req.Header.Set("X-Request-ID", id)
	}
	log.Debug("server -> "+strings.ToUpper(peer)+" request", "from", "server", "to", peer, "method", req.Method, "bytes", req.ContentLength)
	start := time.Now()
	resp, err := client.Do(req)
	elapsed := time.Since(start)
	ResponseTime.WithLabelValues(peer, operation).Observe(elapsed.Seconds())
	result := "ok"
	level := slog.LevelDebug
	status := 0
	switch {
	case errors.Is(err, context.Canceled):
		result = "canceled"
	case errors.Is(err, context.DeadlineExceeded):
		result = "timeout"
		level = slog.LevelWarn
	case errors.Is(err, syscall.ECONNREFUSED):
		result = "connection_refused"
		level = slog.LevelWarn
	case err != nil:
		result = "transport_error"
		var dns *net.DNSError
		if errors.As(err, &dns) {
			result = "dns_error"
		}
		level = slog.LevelWarn
	default:
		status = resp.StatusCode
		if status < 200 || status >= 300 {
			result = "http_error"
			level = slog.LevelWarn
		}
	}
	Requests.WithLabelValues(peer, operation, result).Inc()
	log.Log(ctx, level, strings.ToUpper(peer)+" -> server response headers", "from", peer, "to", "server", "status", status, "result", result, "elapsed", elapsed)
	t, _ := ctx.Value(traceKey{}).(*trace)
	if err != nil {
		t.record(peer, 0, 0, elapsed)
	} else if log.Enabled(ctx, slog.LevelDebug) {
		resp.Body = &loggedBody{ReadCloser: resp.Body, log: log, peer: peer, start: start, trace: t, sent: req.ContentLength}
	}
	return resp, err
}

// Count bytes as the caller consumes the stream. Never buffer the body or
// delay delivery of a speech packet for logging.
type loggedBody struct {
	io.ReadCloser
	trace *trace
	sent  int64
	log   *slog.Logger
	peer  string
	start time.Time
	bytes int64
	first time.Duration
}

func (b *loggedBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if n > 0 && b.bytes == 0 {
		b.first = time.Since(b.start)
	}
	b.bytes += int64(n)
	return n, err
}

func (b *loggedBody) Close() error {
	err := b.ReadCloser.Close()
	elapsed := time.Since(b.start)
	b.trace.record(b.peer, b.sent, b.bytes, elapsed)
	b.log.Debug(strings.ToUpper(b.peer)+" -> server response body", "from", b.peer, "to", "server", "bytes", b.bytes, "first_byte", b.first, "elapsed", elapsed)
	return err
}
