package turn

import (
	"context"
	"encoding/base64"
	"fmt"
	"math"
	"strings"
	"sync"
	"time"

	"github.com/hangxie/home-chat/server/internal/audio"
	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
)

// Codec IDs matching the binary WebSocket frame header.
const (
	CodecPCM  byte = 0
	CodecOpus byte = 1
)

// TTSOverrides carries optional Advanced Settings overrides for a turn.
type TTSOverrides struct {
	TaskType        string  `json:"task_type,omitempty"`
	ReuseRefAudio   bool    `json:"reuse_ref_audio,omitempty"`
	RefAudio        string  `json:"ref_audio,omitempty"`
	RefText         string  `json:"ref_text,omitempty"`
	XVectorOnlyMode bool    `json:"x_vector_only_mode,omitempty"`
	Speed           float64 `json:"speed,omitempty"`
	Instructions    string  `json:"instructions,omitempty"`
	Seed            *int    `json:"seed,omitempty"`
}

// Request describes a single voice or text turn initiated by a client.
type Request struct {
	TurnID        uint32
	Text          string
	Audio         []byte
	AudioFormat   string
	Codec         string // "opus" or "pcm"
	History       []backend.Message
	Summary       string
	SystemPrompt  string
	Model         string
	MaxTokens     int
	ContextTokens int
	Voice         string
	TTS           TTSOverrides
}

// CompactRequest describes a background conversation compaction request.
type CompactRequest struct {
	History      []backend.Message
	Summary      string
	SystemPrompt string
	Model        string
}

// CompactResult is returned after compaction completes.
type CompactResult struct {
	Summary string `json:"summary"`
	Keep    int    `json:"keep"`
}

// Timings captures per-turn latency metrics.
type Timings struct {
	STT           *float64 `json:"stt,omitempty"`
	LLMFirstToken *float64 `json:"llm_first_token,omitempty"`
	FirstAudio    *float64 `json:"first_audio,omitempty"`
	LLMDone       *float64 `json:"llm_done,omitempty"`
}

// AudioFrame is a binary TTS audio payload emitted during a turn.
type AudioFrame struct {
	TurnID     uint32
	ChunkIndex uint16
	Codec      byte
	ChunkEnd   bool
	Data       []byte
}

// Backend defines the upstream service operations needed by Orchestrator.
type Backend interface {
	ListModels(ctx context.Context) ([]string, error)
	ListVoices(ctx context.Context) ([]string, error)
	Transcribe(ctx context.Context, audioBytes []byte, ext, contentType string) (backend.TranscriptResult, error)
	StreamChat(ctx context.Context, req backend.ChatRequest, onDelta func(string) error, onUsage func(backend.TokenUsage)) error
	Summarize(ctx context.Context, messages []backend.Message, model string) (string, error)
	StreamTTS(ctx context.Context, req backend.TTSRequest, onPCM func(pcm []byte, sampleRate int) error) error
}

// ToolExecutor is an optional extension hook for future MCP tool execution.
type ToolExecutor interface {
	Tools() []any
	Execute(ctx context.Context, name string, argsJSON string) (string, error)
}

// Orchestrator executes the STT -> LLM -> TextChunker -> TTS (+ Opus) pipeline.
type Orchestrator struct {
	cfg     config.Config
	backend Backend
	tools   ToolExecutor

	modelMu         sync.RWMutex
	fallbackModel   string
	nextModelLookup time.Time
}

// NewOrchestrator creates a Turn Orchestrator.
func NewOrchestrator(cfg config.Config, b Backend) *Orchestrator {
	return &Orchestrator{cfg: cfg, backend: b}
}

// SetToolExecutor registers an optional MCP tool executor (reserved for Phase 4).
func (o *Orchestrator) SetToolExecutor(exec ToolExecutor) {
	o.tools = exec
}

// RunTurn runs one full turn, invoking emitJSON for control events and emitAudio for binary audio frames.
// emitAudio must consume or copy frame.Data before returning.
func (o *Orchestrator) RunTurn(
	ctx context.Context,
	req Request,
	emitJSON func(event map[string]any) error,
	emitAudio func(frame AudioFrame) error,
) {
	started := time.Now()
	log := observe.Logger(ctx)
	timings := Timings{}
	text := strings.TrimSpace(req.Text)
	detectedLang := ""

	speed, err := audio.NormalizeSpeed(req.TTS.Speed)
	if err != nil {
		_ = emitJSON(map[string]any{"type": "error", "turn_id": req.TurnID, "stage": "protocol", "message": err.Error()})
		return
	}
	req.TTS.Speed = speed

	// 1. Speech-to-Text for voice turns.
	if len(req.Audio) > 0 {
		format, err := audio.DetectFormat(req.Audio)
		if err != nil {
			_ = emitJSON(map[string]any{
				"type":    "error",
				"turn_id": req.TurnID,
				"stage":   "stt",
				"message": err.Error(),
			})
			return
		}
		res, err := o.backend.Transcribe(ctx, req.Audio, format.Extension, format.ContentType)
		if err != nil {
			if ctx.Err() == nil {
				_ = emitJSON(map[string]any{
					"type":    "error",
					"turn_id": req.TurnID,
					"stage":   "stt",
					"message": err.Error(),
				})
			}
			return
		}
		sttSec := round2(time.Since(started).Seconds())
		timings.STT = &sttSec
		text = strings.TrimSpace(res.Text)
		detectedLang = res.Language
		log.Debug("transcription complete", "peer", "stt", "format", format.Extension, "text_bytes", len(text), "elapsed", time.Since(started))

		if err := emitJSON(map[string]any{
			"type":     "transcript",
			"turn_id":  req.TurnID,
			"text":     text,
			"language": detectedLang,
			"seconds":  sttSec,
			"format":   format.Extension,
		}); err != nil {
			return
		}
		if text == "" {
			_ = emitJSON(map[string]any{
				"type":    "done",
				"turn_id": req.TurnID,
				"reply":   "",
				"timings": timings,
				"compact": false,
			})
			return
		}
	}

	if text == "" {
		_ = emitJSON(map[string]any{
			"type":    "error",
			"turn_id": req.TurnID,
			"stage":   "protocol",
			"message": "turn requires audio or non-empty text",
		})
		return
	}

	// 2. Resolve model, language, and prefix-cache-stable prompt.
	model := o.resolveModel(ctx, req.Model)
	replyLang := ReplyLanguage(text, detectedLang)
	ttsLang := TTSLanguageFor(replyLang)
	userContent := BuildUserMessage(text, replyLang)

	if err := emitJSON(map[string]any{
		"type":    "user",
		"turn_id": req.TurnID,
		"content": userContent,
	}); err != nil {
		return
	}

	systemContent := BuildSystemMessage(req.SystemPrompt, o.cfg.SystemPrompt, req.Summary)
	messages := make([]backend.Message, 0, len(req.History)+2)
	messages = append(messages, backend.Message{Role: "system", Content: systemContent})
	for _, m := range req.History {
		if (m.Role == "user" || m.Role == "assistant") && m.Content != "" {
			messages = append(messages, backend.Message{Role: m.Role, Content: m.Content})
		}
	}
	messages = append(messages, backend.Message{Role: "user", Content: userContent})

	// Determine effective output audio codec.
	useOpus := strings.EqualFold(req.Codec, "opus") && o.cfg.FFmpegAvailable()
	codecName := "pcm"
	codecByte := CodecPCM
	if useOpus {
		codecName = "opus"
		codecByte = CodecOpus
	}

	// 3. Concurrent LLM streaming -> Chunker -> Sequential TTS worker.
	ttsCtx, stopTTS := context.WithCancel(ctx)
	defer stopTTS()
	chunkCh := make(chan string, 32)
	var ttsWG sync.WaitGroup
	var firstAudioMu sync.Mutex
	recordFirstAudio := func() {
		firstAudioMu.Lock()
		defer firstAudioMu.Unlock()
		if timings.FirstAudio == nil {
			s := round2(time.Since(started).Seconds())
			timings.FirstAudio = &s
		}
	}

	ttsWG.Add(1)
	go func() {
		defer ttsWG.Done()
		o.runTTSWorker(ttsCtx, req, ttsLang, useOpus, codecName, codecByte, chunkCh, recordFirstAudio, emitJSON, emitAudio)
	}()

	var replyBuilder strings.Builder
	var usage *backend.TokenUsage
	chunker := NewChunker()

	var tools []any
	if o.tools != nil {
		tools = o.tools.Tools()
	}

	llmErr := o.backend.StreamChat(
		ctx,
		backend.ChatRequest{
			Model:     model,
			Messages:  messages,
			MaxTokens: req.MaxTokens,
			Tools:     tools,
		},
		func(delta string) error {
			if replyBuilder.Len() == 0 {
				s := round2(time.Since(started).Seconds())
				timings.LLMFirstToken = &s
				log.Debug("first token received", "peer", "llm", "elapsed", time.Since(started))
			}
			replyBuilder.WriteString(delta)
			if err := emitJSON(map[string]any{
				"type":    "text",
				"turn_id": req.TurnID,
				"delta":   delta,
			}); err != nil {
				return err
			}
			for _, spokenChunk := range chunker.Feed(delta, false) {
				select {
				case chunkCh <- spokenChunk:
				case <-ctx.Done():
					return ctx.Err()
				}
			}
			return nil
		},
		func(u backend.TokenUsage) {
			uCopy := u
			usage = &uCopy
			log.Debug("token usage", "peer", "llm", "prompt_tokens", u.PromptTokens, "completion_tokens", u.CompletionTokens)
		},
	)

	if llmErr == nil && ctx.Err() == nil {
		for _, spokenChunk := range chunker.Feed("", true) {
			select {
			case chunkCh <- spokenChunk:
			case <-ctx.Done():
			}
		}
	}
	close(chunkCh)

	llmDoneSec := round2(time.Since(started).Seconds())
	timings.LLMDone = &llmDoneSec
	log.Debug("chat stream ended", "peer", "llm", "reply_bytes", replyBuilder.Len(), "elapsed", time.Since(started))

	if llmErr != nil {
		stopTTS()
	}
	ttsWG.Wait()
	if ctx.Err() != nil {
		return
	}
	if llmErr != nil {
		_ = emitJSON(map[string]any{
			"type":    "error",
			"turn_id": req.TurnID,
			"stage":   "llm",
			"message": llmErr.Error(),
		})
		return
	}

	reply := replyBuilder.String()
	ctxThreshold := req.ContextTokens
	if ctxThreshold <= 0 {
		ctxThreshold = o.cfg.ContextTokens
	}
	compact := EstimateContextSize(messages, reply, usage) >= ctxThreshold

	doneEvent := map[string]any{
		"type":    "done",
		"turn_id": req.TurnID,
		"reply":   reply,
		"timings": timings,
		"compact": compact,
	}
	if usage != nil {
		doneEvent["usage"] = usage
	}
	_ = emitJSON(doneEvent)
}

func (o *Orchestrator) runTTSWorker(
	ctx context.Context,
	req Request,
	ttsLang string,
	useOpus bool,
	codecName string,
	codecByte byte,
	chunks <-chan string,
	recordFirstAudio func(),
	emitJSON func(map[string]any) error,
	emitAudio func(AudioFrame) error,
) {
	failed := false
	var chunkIndex uint16

	for text := range chunks {
		if failed || ctx.Err() != nil {
			continue
		}
		if err := o.synthesizeChunk(ctx, req, ttsLang, chunkIndex, text, useOpus, codecName, codecByte, recordFirstAudio, emitJSON, emitAudio); err != nil {
			failed = true
			if ctx.Err() == nil {
				_ = emitJSON(map[string]any{
					"type":    "error",
					"turn_id": req.TurnID,
					"stage":   "tts",
					"message": err.Error(),
				})
			}
			continue
		}
		chunkIndex++
	}
}

func (o *Orchestrator) synthesizeChunk(
	ctx context.Context,
	req Request,
	ttsLang string,
	chunkIndex uint16,
	text string,
	useOpus bool,
	codecName string,
	codecByte byte,
	recordFirstAudio func(),
	emitJSON func(map[string]any) error,
	emitAudio func(AudioFrame) error,
) error {
	ctx = observe.With(ctx, "chunk", chunkIndex)
	speed := req.TTS.Speed
	// FFmpeg can adjust tempo while the TTS service continues streaming at 1x.
	localTempo := speed != 1 && o.cfg.FFmpegAvailable()
	observe.Logger(ctx).Debug("synthesizing speech", "peer", "tts", "text_bytes", len(text), "codec", codecName, "speed", speed, "local_tempo", localTempo)
	var stream *audio.Stream
	metaSent := false

	sendMeta := func(sampleRate int) error {
		if metaSent {
			return nil
		}
		metaSent = true
		return emitJSON(map[string]any{
			"type":        "audio_meta",
			"turn_id":     req.TurnID,
			"index":       chunkIndex,
			"text":        text,
			"codec":       codecName,
			"sample_rate": sampleRate,
		})
	}

	ttsReq := backend.TTSRequest{
		Text:            text,
		Language:        ttsLang,
		Voice:           req.Voice,
		TaskType:        req.TTS.TaskType,
		RefAudio:        req.TTS.RefAudio,
		RefText:         req.TTS.RefText,
		XVectorOnlyMode: req.TTS.XVectorOnlyMode,
		Instructions:    req.TTS.Instructions,
		Seed:            req.TTS.Seed,
	}

	if speed != 1 && !localTempo {
		ttsReq.Speed = speed
	}

	deliver := func(data []byte) error {
		recordFirstAudio()
		return emitAudio(AudioFrame{TurnID: req.TurnID, ChunkIndex: chunkIndex, Codec: codecByte, Data: data})
	}
	streamErr := o.backend.StreamTTS(ctx, ttsReq, func(pcm []byte, sampleRate int) error {
		if err := sendMeta(sampleRate); err != nil {
			return err
		}
		if !useOpus && !localTempo {
			return deliver(pcm)
		}
		if stream == nil {
			var err error
			opts := audio.StreamOptions{SampleRate: sampleRate, Speed: speed, Opus: useOpus}
			stream, err = audio.StartStream(ctx, o.cfg.FFmpegPath, opts, deliver)
			if err != nil {
				return err
			}
		}
		return stream.Write(pcm)
	})

	if stream != nil {
		closeErr := stream.Close()
		if streamErr == nil && closeErr != nil {
			streamErr = closeErr
		}
	}
	if streamErr != nil {
		return streamErr
	}
	if metaSent && ctx.Err() == nil {
		return emitAudio(AudioFrame{
			TurnID:     req.TurnID,
			ChunkIndex: chunkIndex,
			Codec:      codecByte,
			ChunkEnd:   true,
			Data:       nil,
		})
	}
	return nil
}

// Compact folds older history messages into a summary, keeping the latest turns verbatim.
func (o *Orchestrator) Compact(ctx context.Context, req CompactRequest) (CompactResult, error) {
	past := make([]backend.Message, 0, len(req.History))
	for _, m := range req.History {
		if (m.Role == "user" || m.Role == "assistant") && m.Content != "" {
			past = append(past, backend.Message{Role: m.Role, Content: m.Content})
		}
	}
	keep := KeptMessageCount(past)
	if keep == len(past) {
		return CompactResult{Summary: strings.TrimSpace(req.Summary), Keep: keep}, nil
	}

	systemContent := BuildSystemMessage(req.SystemPrompt, o.cfg.SystemPrompt, req.Summary)
	messages := make([]backend.Message, 0, len(past)+1)
	messages = append(messages, backend.Message{Role: "system", Content: systemContent})
	messages = append(messages, past...)

	model := o.resolveModel(ctx, req.Model)
	summary, err := o.backend.Summarize(ctx, messages, model)
	if err != nil {
		return CompactResult{}, fmt.Errorf("compaction failed: %w", err)
	}
	return CompactResult{Summary: summary, Keep: keep}, nil
}

func (o *Orchestrator) resolveModel(ctx context.Context, requested string) string {
	if m := strings.TrimSpace(requested); m != "" {
		return m
	}
	if m := strings.TrimSpace(o.cfg.LLMModel); m != "" {
		return m
	}
	o.modelMu.RLock()
	cached := o.fallbackModel
	fresh := time.Now().Before(o.nextModelLookup)
	o.modelMu.RUnlock()
	if fresh {
		return cached
	}
	models, err := o.backend.ListModels(ctx)
	o.modelMu.Lock()
	defer o.modelMu.Unlock()
	if err != nil {
		// A concurrent successful discovery may already have refreshed the cache.
		if o.fallbackModel != "" && ctx.Err() == nil && !time.Now().Before(o.nextModelLookup) {
			o.nextModelLookup = time.Now().Add(10 * time.Second)
			observe.Logger(ctx).Warn("model discovery failed, retrying after 10s", "peer", "llm")
		}
		return o.fallbackModel
	}
	if len(models) == 0 {
		return ""
	}
	o.fallbackModel = models[0]
	o.nextModelLookup = time.Now().Add(time.Minute)
	return o.fallbackModel
}

func round2(v float64) float64 {
	return math.Round(v*100) / 100
}

// ReferenceAudio canonicalizes uploaded clips so a TTS host never receives a client-supplied URL or path.
func ReferenceAudio(raw string) (string, error) {
	header, encoded, ok := strings.Cut(raw, ",")
	if !ok || !strings.HasPrefix(header, "data:") || !strings.HasSuffix(header, ";base64") || len(encoded) > base64.StdEncoding.EncodedLen(8<<20) {
		return "", fmt.Errorf("reference must be an uploaded audio clip up to 8 MiB")
	}
	clip, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(clip) > 8<<20 {
		return "", fmt.Errorf("invalid reference audio")
	}
	f, err := audio.DetectFormat(clip)
	if err != nil {
		return "", err
	}
	return "data:" + f.ContentType + ";base64," + base64.StdEncoding.EncodeToString(clip), nil
}
