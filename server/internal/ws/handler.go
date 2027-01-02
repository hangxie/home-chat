package ws

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/hangxie/home-chat/server/internal/audio"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
	"github.com/hangxie/home-chat/server/internal/turn"
)

const (
	pingInterval = 25 * time.Second
	pingTimeout  = 10 * time.Second
	writeTimeout = 30 * time.Second
)

// Handler upgrades HTTP requests to WebSocket connections and manages per-socket turns.
type Handler struct {
	cfg          config.Config
	orchestrator *turn.Orchestrator
	mu           sync.Mutex
	sessions     sync.WaitGroup
	draining     chan struct{}
	forceClose   <-chan struct{}
}

// NewHandler creates a WebSocket Handler.
func NewHandler(cfg config.Config, orchestrator *turn.Orchestrator) *Handler {
	return &Handler{cfg: cfg, orchestrator: orchestrator, draining: make(chan struct{})}
}

func (h *Handler) shuttingDown() bool {
	select {
	case <-h.draining:
		return true
	default:
		return false
	}
}

// Shutdown rejects upgrades and lets active replies finish within the HTTP drain window.
func (h *Handler) Shutdown(ctx context.Context) error {
	h.mu.Lock()
	if !h.shuttingDown() {
		h.forceClose = ctx.Done()
		close(h.draining)
	}
	h.mu.Unlock()
	done := make(chan struct{})
	go func() { h.sessions.Wait(); close(done) }()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// ServeHTTP handles WS /api/ws.
func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h.mu.Lock()
	if h.shuttingDown() {
		h.mu.Unlock()
		http.Error(w, "server shutting down", http.StatusServiceUnavailable)
		return
	}
	h.sessions.Add(1)
	h.mu.Unlock()
	defer h.sessions.Done()
	patterns := h.originPatterns(r)
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OriginPatterns: patterns,
	})
	if err != nil {
		observe.Logger(r.Context()).Warn("WebSocket upgrade failed")
		return
	}
	defer conn.CloseNow()
	log := observe.Logger(r.Context())
	observe.Connections.Inc()
	defer observe.Connections.Dec()
	log.Info("client connected")
	defer log.Info("client disconnected")

	maxBytes := h.cfg.MaxUploadBytes
	if maxBytes <= 0 {
		maxBytes = 32 * 1024 * 1024
	}
	conn.SetReadLimit(maxBytes)

	connCtx, connCancel := context.WithCancel(r.Context())

	s := &session{
		conn:         conn,
		orchestrator: h.orchestrator,
		maxAudio:     maxBytes,
		connCtx:      connCtx,
		draining:     h.draining,
	}
	defer s.workers.Wait()
	defer s.cancelActive(0)
	defer connCancel()
	s.workers.Go(func() { s.pingLoop(connCancel) })
	s.workers.Go(func() {
		select {
		case <-connCtx.Done():
			return
		case <-h.draining:
		}
		// Idle sockets and background compactions can close immediately.
		s.turnMu.Lock()
		current := s.active
		s.turnMu.Unlock()
		if current != nil {
			select {
			case <-current.ctx.Done():
			case <-h.forceClose:
			case <-connCtx.Done():
			}
		}
		connCancel()
	})
	s.readLoop()
}

func (h *Handler) originPatterns(r *http.Request) []string {
	patterns := make([]string, 0, 3)
	if r.Host != "" {
		patterns = append(patterns, r.Host)
	}
	if h.cfg.PublicURL != "" {
		if u, err := url.Parse(h.cfg.PublicURL); err == nil && u.Host != "" {
			patterns = append(patterns, u.Host)
		}
	}
	return patterns
}

type clientTurn struct {
	received int
	sent     atomic.Int64
	ctx      context.Context
	started  time.Time
	cancel   context.CancelFunc
	req      turn.Request
	buf      bytes.Buffer
}

type session struct {
	conn         *websocket.Conn
	orchestrator *turn.Orchestrator
	maxAudio     int64
	connCtx      context.Context
	draining     <-chan struct{}

	workers    sync.WaitGroup
	compacting atomic.Bool
	reference  string // owned by the socket read loop
	writeMu    sync.Mutex

	turnMu  sync.Mutex
	active  *clientTurn
	pending *clientTurn
}

func (s *session) pingLoop(cancelConn context.CancelFunc) {
	ticker := time.NewTicker(pingInterval)
	defer ticker.Stop()
	for {
		select {
		case <-s.connCtx.Done():
			return
		case <-ticker.C:
			pCtx, pCancel := context.WithTimeout(s.connCtx, pingTimeout)
			err := s.conn.Ping(pCtx)
			pCancel()
			if err != nil {
				observe.Logger(s.connCtx).Warn("WebSocket ping failed")
				cancelConn()
				return
			}
		}
	}
}

func (s *session) readLoop() {
	for {
		msgType, data, err := s.conn.Read(s.connCtx)
		if err != nil {
			var closeErr websocket.CloseError
			if !errors.As(err, &closeErr) && s.connCtx.Err() == nil {
				observe.Logger(s.connCtx).Debug("WebSocket read ended")
			}
			return
		}

		switch msgType {
		case websocket.MessageText:
			s.handleText(data)
		case websocket.MessageBinary:
			s.handleBinary(data)
		}
	}
}

func (s *session) handleText(data []byte) {
	var msg ClientMessage
	if err := json.Unmarshal(data, &msg); err != nil {
		_ = s.sendJSON(s.connCtx, map[string]any{
			"type":    "error",
			"turn_id": 0,
			"stage":   "protocol",
			"message": "invalid JSON message: " + err.Error(),
		})
		return
	}

	log := observe.Logger(s.connCtx)
	select {
	case <-s.draining:
		if msg.Type == "turn.start" {
			_ = s.sendJSON(s.connCtx, map[string]any{
				"type": "error", "turn_id": msg.TurnID, "stage": "protocol",
				"message": "Server restarting. Please try again after reconnecting.",
			})
		}
		if msg.Type != "turn.cancel" {
			return
		}
	default:
	}
	switch msg.Type {
	case "turn.start":
		s.handleTurnStart(msg, len(data))
	case "turn.audio_end":
		s.handleAudioEnd(msg.TurnID, len(data))
	case "turn.cancel":
		s.cancelActive(msg.TurnID)
	case "compact":
		ctx := observe.StartTrace(s.connCtx)
		observe.Logger(ctx).Debug("received compact", "from", "client", "to", "server", "bytes", len(data), "history_messages", len(msg.History))
		if !s.compacting.CompareAndSwap(false, true) {
			_ = s.sendJSON(ctx, map[string]any{"type": "compact.error", "req_id": msg.ReqID, "message": "compaction already running"})
			observe.TraceSummary(ctx, "operation", "compact", "result", "busy", "client_request_bytes", len(data))
			return
		}
		s.workers.Go(func() { defer s.compacting.Store(false); s.handleCompact(ctx, msg, len(data)) })
	case "ping":
		log.Log(s.connCtx, observe.Trace, "received ping")
		_ = s.sendJSON(s.connCtx, map[string]any{"type": "pong"})
	default:
		_ = s.sendJSON(s.connCtx, map[string]any{
			"type":    "error",
			"turn_id": msg.TurnID,
			"stage":   "protocol",
			"message": "unknown message type: " + msg.Type,
		})
	}
}

func (s *session) resolveReference(tts *turn.TTSOverrides) error {
	if tts.ReuseRefAudio {
		if s.reference == "" || tts.RefAudio != "" {
			return errors.New("no cached reference or conflicting reference")
		}
		tts.RefAudio = s.reference
		return nil
	}
	s.reference = ""
	if tts.RefAudio == "" {
		return nil
	}
	ref, err := turn.ReferenceAudio(tts.RefAudio)
	if err != nil {
		return err
	}
	s.reference = ref
	tts.RefAudio = ref
	return nil
}

func (s *session) handleTurnStart(msg ClientMessage, size int) {
	if msg.TurnID == 0 {
		_ = s.sendJSON(s.connCtx, map[string]any{
			"type":    "error",
			"turn_id": 0,
			"stage":   "protocol",
			"message": "turn.start requires non-zero turn_id",
		})
		return
	}

	// Reject invalid turns before cancelling the current turn or accepting audio.
	if _, err := audio.NormalizeSpeed(msg.TTS.Speed); err != nil {
		_ = s.sendJSON(s.connCtx, map[string]any{"type": "error", "turn_id": msg.TurnID, "stage": "protocol", "message": err.Error()})
		return
	}

	// Implicitly cancel any previous turn on this connection.
	s.cancelActive(0)

	req := turn.Request{
		TurnID:        msg.TurnID,
		Text:          msg.Text,
		AudioFormat:   msg.AudioFormat,
		Codec:         msg.Codec,
		History:       msg.History,
		Summary:       msg.Summary,
		SystemPrompt:  msg.SystemPrompt,
		Model:         msg.Model,
		MaxTokens:     msg.MaxTokens,
		ContextTokens: msg.ContextTokens,
		Voice:         msg.Voice,
		TTS:           msg.TTS,
	}

	ctx, cancel := context.WithCancel(observe.With(observe.StartTrace(s.connCtx), "turn_id", msg.TurnID))
	if err := s.resolveReference(&req.TTS); err != nil {
		defer cancel()
		_ = s.sendJSON(ctx, map[string]any{"type": "error", "turn_id": msg.TurnID, "stage": "protocol", "message": err.Error()})
		return
	}
	current := &clientTurn{received: size, ctx: ctx, started: time.Now(), cancel: cancel, req: req}
	observe.Logger(ctx).Debug("received turn.start", "from", "client", "to", "server", "bytes", size, "expect_audio", msg.ExpectAudio, "history_messages", len(msg.History))
	if msg.ExpectAudio {
		s.turnMu.Lock()
		s.pending = current
		s.turnMu.Unlock()
		return
	}

	s.launchTurn(current)
}

func (s *session) handleBinary(frame []byte) {
	turnID, payload, err := ParseUplinkBinary(frame)
	if err != nil {
		_ = s.sendJSON(s.connCtx, map[string]any{
			"type":    "error",
			"turn_id": 0,
			"stage":   "protocol",
			"message": err.Error(),
		})
		return
	}

	s.turnMu.Lock()
	pending := s.pending
	if pending == nil || pending.req.TurnID != turnID {
		s.turnMu.Unlock()
		observe.Logger(s.connCtx).Debug("dropped stale audio", "turn_id", turnID, "bytes", len(payload))
		return
	}
	if int64(pending.buf.Len()+len(payload)) > s.maxAudio {
		s.pending = nil
		s.turnMu.Unlock()
		defer pending.cancel()
		_ = s.sendJSON(pending.ctx, map[string]any{
			"type":    "error",
			"turn_id": turnID,
			"stage":   "stt",
			"message": "uploaded audio exceeds size limit",
		})
		return
	}
	pending.received += len(frame)
	pending.buf.Write(payload)
	s.turnMu.Unlock()
	observe.AudioBytes.WithLabelValues("in").Add(float64(len(payload)))
	observe.Logger(pending.ctx).Debug("received client audio", "from", "client", "to", "server", "bytes", len(payload), "frame_bytes", len(frame))
}

func (s *session) handleAudioEnd(turnID uint32, size int) {
	s.turnMu.Lock()
	pending := s.pending
	if pending == nil || pending.req.TurnID != turnID {
		s.turnMu.Unlock()
		return
	}
	s.pending = nil
	pending.received += size
	pending.req.Audio = pending.buf.Bytes()
	s.turnMu.Unlock()
	observe.Logger(pending.ctx).Debug("received turn.audio_end", "from", "client", "to", "server", "bytes", size, "audio_bytes", len(pending.req.Audio), "upload", time.Since(pending.started))
	s.launchTurn(pending)
}

func (s *session) launchTurn(current *clientTurn) {
	s.turnMu.Lock()
	select {
	case <-s.draining:
		s.turnMu.Unlock()
		current.cancel()
		return
	default:
	}
	s.active = current
	s.turnMu.Unlock()
	s.workers.Go(func() {
		defer current.cancel()
		s.runTurn(current)
		s.turnMu.Lock()
		if s.active == current {
			s.active = nil
		}
		s.turnMu.Unlock()
	})
}

func (s *session) runTurn(current *clientTurn) {
	ctx, req := current.ctx, current.req
	log := observe.Logger(ctx)
	started := time.Now()
	observe.ActiveTurns.Inc()
	defer observe.ActiveTurns.Dec()
	log.Info("turn started", "audio_bytes", len(req.Audio), "text_bytes", len(req.Text))
	// LLM and TTS can report failures concurrently. Only the TTS worker emits audio.
	var failed atomic.Bool
	var sent, chunkBytes, frames int
	s.orchestrator.RunTurn(ctx, req, func(event map[string]any) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		err := s.sendEvent(ctx, event, &current.sent)
		if err != nil || event["type"] == "error" {
			failed.Store(true)
		}
		return err
	}, func(frame turn.AudioFrame) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		writeStart := time.Now()
		if err := s.write(ctx, websocket.MessageBinary, EncodeDownlinkBinary(frame)); err != nil {
			failed.Store(true)
			return err
		}
		if sent == 0 && len(frame.Data) > 0 {
			elapsed := time.Since(started)
			observe.FirstAudio.Observe(elapsed.Seconds())
			log.Debug("first audio sent", "elapsed", elapsed)
		}
		current.sent.Add(int64(len(frame.Data) + downlinkHeaderBytes))
		sent += len(frame.Data)
		chunkBytes += len(frame.Data)
		frames++
		if frame.ChunkEnd {
			log.Debug("sent audio chunk", "from", "server", "to", "client", "chunk", frame.ChunkIndex, "bytes", chunkBytes, "frames", frames, "elapsed", time.Since(started))
			chunkBytes, frames = 0, 0
		}
		observe.AudioBytes.WithLabelValues("out").Add(float64(len(frame.Data)))
		log.Log(ctx, observe.Trace, "sent client audio", "from", "server", "to", "client", "chunk", frame.ChunkIndex, "bytes", len(frame.Data), "end", frame.ChunkEnd, "write", time.Since(writeStart))
		return nil
	})
	result := "completed"
	if ctx.Err() != nil {
		result = "canceled"
	} else if failed.Load() {
		result = "failed"
	}
	elapsed := time.Since(started)
	observe.Turns.WithLabelValues(result).Inc()
	observe.TurnDuration.Observe(elapsed.Seconds())
	roundTrip := time.Since(current.started)
	log.Info("turn finished", "result", result, "audio_bytes", sent, "elapsed", elapsed, "round_trip", roundTrip)
	observe.TraceSummary(ctx, "result", result, "client_request_bytes", current.received, "client_response_bytes", current.sent.Load(), "elapsed", roundTrip)
}

func (s *session) cancelActive(turnID uint32) {
	s.turnMu.Lock()
	current := s.active
	if current == nil {
		current = s.pending
	}
	if current == nil || (turnID != 0 && current.req.TurnID != turnID) {
		s.turnMu.Unlock()
		if turnID != 0 {
			observe.Logger(s.connCtx).Debug("ignored stale turn.cancel", "turn_id", turnID)
		}
		return
	}
	s.pending, s.active = nil, nil
	s.turnMu.Unlock()
	if turnID != 0 {
		observe.Logger(current.ctx).Info("received turn.cancel", "from", "client", "to", "server")
	}
	current.cancel()
}

func (s *session) handleCompact(ctx context.Context, msg ClientMessage, size int) {
	start := time.Now()
	var sent atomic.Int64
	result := "completed"
	defer func() {
		observe.TraceSummary(ctx, "operation", "compact", "result", result, "client_request_bytes", size, "client_response_bytes", sent.Load(), "elapsed", time.Since(start))
	}()
	res, err := s.orchestrator.Compact(ctx, turn.CompactRequest{
		History:      msg.History,
		Summary:      msg.Summary,
		SystemPrompt: msg.SystemPrompt,
		Model:        msg.Model,
	})
	if s.connCtx.Err() != nil {
		result = "canceled"
		return
	}
	event := map[string]any{"type": "compact.done", "req_id": msg.ReqID, "summary": res.Summary, "keep": res.Keep}
	if err != nil {
		result = "failed"
		event = map[string]any{"type": "compact.error", "req_id": msg.ReqID, "message": err.Error()}
	}
	if s.sendEvent(ctx, event, &sent) != nil {
		result = "failed"
	}
}

func (s *session) sendJSON(ctx context.Context, v map[string]any) error {
	return s.sendEvent(ctx, v, nil)
}

func (s *session) sendEvent(ctx context.Context, v map[string]any, total *atomic.Int64) error {
	if id := observe.TraceID(ctx); id != "" {
		v["trace_id"] = id
	}
	payload, err := json.Marshal(v)
	if err != nil {
		return err
	}
	start := time.Now()
	err = s.write(ctx, websocket.MessageText, payload)
	if total != nil && err == nil {
		total.Add(int64(len(payload)))
	}
	level := slog.LevelDebug
	if v["type"] == "text" {
		level = observe.Trace
	}
	if err != nil || v["type"] == "error" || v["type"] == "compact.error" {
		level = slog.LevelWarn
	}
	log := observe.Logger(ctx)
	if log.Enabled(ctx, level) {
		attrs := []any{"from", "server", "to", "client", "event", v["type"], "bytes", len(payload), "write", time.Since(start)}
		for _, key := range []string{"stage", "index", "codec", "sample_rate", "format"} {
			if value, ok := v[key]; ok {
				attrs = append(attrs, key, value)
			}
		}
		if err != nil {
			attrs = append(attrs, "failed", true)
		}
		log.Log(ctx, level, "client event", attrs...)
	}
	return err
}

func (s *session) write(ctx context.Context, kind websocket.MessageType, payload []byte) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	// A canceled write closes the whole WebSocket. Finish an in-progress
	// write under the connection deadline even if this turn is interrupted.
	writeCtx, cancel := context.WithTimeout(s.connCtx, writeTimeout)
	defer cancel()
	return s.conn.Write(writeCtx, kind, payload)
}
