package backend

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"mime/multipart"
	"net"
	"net/http"
	"net/textproto"
	"strconv"
	"strings"
	"time"

	"github.com/hangxie/home-chat/server/internal/audio"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
)

const (
	connectTimeout     = 10 * time.Second
	responseHdrTimeout = 120 * time.Second
	ttsBusyWait        = 20 * time.Second
	ttsBusyPoll        = 300 * time.Millisecond
	llmRetryDelay      = 1 * time.Second
)

// Error represents a non-2xx or protocol error returned by an upstream backend.
type Error struct {
	Service string
	Status  int
	Message string
}

func (e *Error) Error() string {
	return fmt.Sprintf("%s returned %d: %s", e.Service, e.Status, e.Message)
}

// Message is a single OpenAI chat completions message.
type Message struct {
	Role       string `json:"role"`
	Content    string `json:"content"`
	Name       string `json:"name,omitempty"`
	ToolCallID string `json:"tool_call_id,omitempty"`
}

// TokenUsage reports LLM token consumption including prefix-cache hits.
type TokenUsage struct {
	PromptTokens     int  `json:"prompt_tokens"`
	CompletionTokens int  `json:"completion_tokens"`
	CachedTokens     *int `json:"cached_tokens,omitempty"`
}

// TranscriptResult is returned by POST /audio/transcriptions.
type TranscriptResult struct {
	Text     string `json:"text"`
	Language string `json:"language,omitempty"`
}

// ChatRequest configures a streaming LLM chat completion request.
type ChatRequest struct {
	Model     string
	Messages  []Message
	MaxTokens int
	// Tools is reserved for future MCP tool-calling support.
	Tools []any
}

// TTSRequest configures a streaming TTS synthesis request.
type TTSRequest struct {
	Text            string
	Language        string
	Voice           string
	TaskType        string
	RefAudio        string
	RefText         string
	XVectorOnlyMode bool
	Speed           float64
	Instructions    string
	Seed            *int
}

// Client manages persistent keep-alive HTTP connections to STT, LLM, and TTS backends.
type Client struct {
	cfg        config.Config
	httpClient *http.Client
}

// NewClient constructs a Client with a tuned keep-alive transport.
func NewClient(cfg config.Config) *Client {
	transport := &http.Transport{
		DialContext: (&net.Dialer{
			Timeout:   connectTimeout,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		MaxIdleConns:          64,
		MaxIdleConnsPerHost:   16,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   connectTimeout,
		ResponseHeaderTimeout: responseHdrTimeout,
		ForceAttemptHTTP2:     false,
	}
	return &Client{
		cfg: cfg,
		httpClient: &http.Client{
			Transport: transport,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}
}

// CloseIdleConnections releases idle upstream keep-alive connections.
func (c *Client) CloseIdleConnections() {
	c.httpClient.CloseIdleConnections()
}

// ListVoices queries GET {tts_url}/audio/voices.
func (c *Client) ListVoices(ctx context.Context) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	body, err := c.getJSON(ctx, "TTS", "voices", c.cfg.TTSURL+"/audio/voices", c.cfg.TTSToken)
	if err != nil {
		return nil, err
	}
	var payload struct {
		Voices []string `json:"voices"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, &Error{Service: "TTS", Status: 200, Message: "invalid /audio/voices payload"}
	}
	if payload.Voices == nil {
		return []string{}, nil
	}
	return payload.Voices, nil
}

// ListModels queries GET {llm_url}/models.
func (c *Client) ListModels(ctx context.Context) ([]string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()

	body, err := c.getJSON(ctx, "LLM", "models", c.cfg.LLMURL+"/models", c.cfg.LLMToken)
	if err != nil {
		return nil, err
	}
	var payload struct {
		Data []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, &Error{Service: "LLM", Status: 200, Message: "invalid /models payload"}
	}
	models := make([]string, 0, len(payload.Data))
	for _, m := range payload.Data {
		if id := strings.TrimSpace(m.ID); id != "" {
			models = append(models, id)
		}
	}
	return models, nil
}

// Transcribe posts audio bytes to POST {stt_url}/audio/transcriptions.
func (c *Client) Transcribe(ctx context.Context, audioBytes []byte, ext, contentType string) (TranscriptResult, error) {
	var body bytes.Buffer
	writer := multipart.NewWriter(&body)
	if err := writer.WriteField("response_format", "verbose_json"); err != nil {
		return TranscriptResult{}, err
	}
	model := c.cfg.STTModel
	if model == "" {
		model = "whisper"
	}
	if err := writer.WriteField("model", model); err != nil {
		return TranscriptResult{}, err
	}
	partHeader := make(textproto.MIMEHeader)
	partHeader.Set("Content-Disposition", fmt.Sprintf(`form-data; name="file"; filename="speech.%s"`, ext))
	partHeader.Set("Content-Type", contentType)
	part, err := writer.CreatePart(partHeader)
	if err != nil {
		return TranscriptResult{}, err
	}
	if _, err := part.Write(audioBytes); err != nil {
		return TranscriptResult{}, err
	}
	if err := writer.Close(); err != nil {
		return TranscriptResult{}, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.STTURL+"/audio/transcriptions", &body)
	if err != nil {
		return TranscriptResult{}, err
	}
	req.Header.Set("Content-Type", writer.FormDataContentType())
	setAuth(req, c.cfg.STTToken)

	resp, err := observe.Do(c.httpClient, req, "stt", "transcribe")
	if err != nil {
		return TranscriptResult{}, err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return TranscriptResult{}, readBackendError("STT", resp)
	}
	var out TranscriptResult
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&out); err != nil {
		return TranscriptResult{}, &Error{Service: "STT", Status: 200, Message: "invalid transcription response"}
	}
	out.Text = strings.TrimSpace(out.Text)
	return out, nil
}

// StreamChat calls POST {llm_url}/chat/completions with stream=true, retrying once
// after 1s on connection error or 5xx before any token has arrived.
func (c *Client) StreamChat(
	ctx context.Context,
	reqSpec ChatRequest,
	onDelta func(delta string) error,
	onUsage func(usage TokenUsage),
) error {
	model := strings.TrimSpace(reqSpec.Model)
	if model == "" {
		model = c.cfg.LLMModel
	}
	maxTokens := reqSpec.MaxTokens
	if maxTokens <= 0 {
		maxTokens = c.cfg.LLMMaxTokens
	}
	payload := map[string]any{
		"model":                model,
		"messages":             reqSpec.Messages,
		"stream":               true,
		"max_tokens":           maxTokens,
		"chat_template_kwargs": map[string]any{"enable_thinking": false},
		"stream_options":       map[string]any{"include_usage": true},
	}
	if len(reqSpec.Tools) > 0 {
		payload["tools"] = reqSpec.Tools
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	var resp *http.Response
	for attempt := 1; attempt <= 2; attempt++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.LLMURL+"/chat/completions", bytes.NewReader(bodyBytes))
		if err != nil {
			return err
		}
		req.Header.Set("Content-Type", "application/json")
		setAuth(req, c.cfg.LLMToken)

		resp, err = observe.Do(c.httpClient, req, "llm", "chat")
		if err == nil && resp.StatusCode >= 200 && resp.StatusCode < 300 {
			break
		}
		var bErr *Error
		if err == nil {
			bErr = readBackendError("LLM", resp)
			_ = resp.Body.Close()
			resp = nil
			err = bErr
		}
		if attempt == 2 || ctx.Err() != nil || (bErr != nil && bErr.Status < 500) {
			return err
		}
		observe.Logger(ctx).Debug("retrying request", "peer", "llm", "delay", llmRetryDelay)
		if err := sleepCtx(ctx, llmRetryDelay); err != nil {
			return err
		}
	}
	defer resp.Body.Close()

	events := newSSEReader(resp.Body)
	for {
		data, err := events.next()
		if errors.Is(err, io.EOF) && ctx.Err() == nil {
			return &Error{Service: "LLM", Status: 200, Message: "stream ended before [DONE]"}
		}
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		if len(data) == 0 {
			continue
		}
		if string(data) == doneMarker {
			return ctx.Err()
		}
		var event struct {
			Error any `json:"error"`
			Usage *struct {
				PromptTokens        int `json:"prompt_tokens"`
				CompletionTokens    int `json:"completion_tokens"`
				PromptTokensDetails *struct {
					CachedTokens *int `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"usage"`
			Choices []struct {
				Delta struct {
					Content string `json:"content"`
				} `json:"delta"`
			} `json:"choices"`
		}
		if data[0] != '{' || json.Unmarshal(data, &event) != nil {
			return &Error{Service: "LLM", Status: http.StatusBadGateway, Message: "invalid LLM stream event"}
		}
		if event.Error != nil {
			return &Error{Service: "LLM", Status: 200, Message: extractErrorMessage(event.Error)}
		}
		if event.Usage != nil && onUsage != nil {
			u := TokenUsage{
				PromptTokens:     event.Usage.PromptTokens,
				CompletionTokens: event.Usage.CompletionTokens,
			}
			if event.Usage.PromptTokensDetails != nil {
				u.CachedTokens = event.Usage.PromptTokensDetails.CachedTokens
			}
			onUsage(u)
		}
		if len(event.Choices) > 0 && event.Choices[0].Delta.Content != "" {
			observe.Logger(ctx).Log(ctx, observe.Trace, "received text delta", "from", "llm", "to", "server", "bytes", len(event.Choices[0].Delta.Content))
			if err := onDelta(event.Choices[0].Delta.Content); err != nil {
				return err
			}
		}
	}
}

// Summarize runs a non-streaming compaction call appending SummaryRequest.
func (c *Client) Summarize(ctx context.Context, messages []Message, model string) (string, error) {
	if strings.TrimSpace(model) == "" {
		model = c.cfg.LLMModel
	}
	full := make([]Message, 0, len(messages)+1)
	full = append(full, messages...)
	full = append(full, Message{Role: "user", Content: config.SummaryRequest})

	payload := map[string]any{
		"model":                model,
		"messages":             full,
		"stream":               false,
		"max_tokens":           config.SummaryMaxTokens,
		"chat_template_kwargs": map[string]any{"enable_thinking": false},
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.LLMURL+"/chat/completions", bytes.NewReader(bodyBytes))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	setAuth(req, c.cfg.LLMToken)

	resp, err := observe.Do(c.httpClient, req, "llm", "summarize")
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", readBackendError("LLM", resp)
	}
	var out struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&out); err != nil {
		return "", err
	}
	if len(out.Choices) == 0 || strings.TrimSpace(out.Choices[0].Message.Content) == "" {
		return "", errors.New("LLM returned empty summary")
	}
	return strings.TrimSpace(out.Choices[0].Message.Content), nil
}

// StreamTTS delivers mono 16-bit LE PCM from /audio/speech.
// onPCM must consume or copy each slice before returning.
// Backend-adjusted speed requires a non-streaming response for each sentence chunk.
func (c *Client) StreamTTS(
	ctx context.Context,
	reqSpec TTSRequest,
	onPCM func(pcm []byte, sampleRate int) error,
) error {
	if onPCM == nil {
		return errors.New("missing PCM callback")
	}
	speed, err := audio.NormalizeSpeed(reqSpec.Speed)
	if err != nil {
		return err
	}
	model := c.cfg.TTSModel
	if model == "" {
		model = "tts"
	}
	taskType := strings.TrimSpace(reqSpec.TaskType)
	if taskType == "" {
		taskType = "Base"
	}
	lang := strings.TrimSpace(reqSpec.Language)
	if lang == "" {
		lang = "auto"
	}

	payload := map[string]any{
		"model":           model,
		"task_type":       taskType,
		"input":           reqSpec.Text,
		"language":        lang,
		"response_format": "pcm",
	}

	if ref := strings.TrimSpace(reqSpec.RefAudio); ref != "" {
		payload["ref_audio"] = ref
		if rt := strings.TrimSpace(reqSpec.RefText); rt != "" {
			payload["ref_text"] = rt
		}
		if reqSpec.XVectorOnlyMode {
			payload["x_vector_only_mode"] = true
		}
	} else {
		voice := strings.TrimSpace(reqSpec.Voice)
		if voice == "" {
			voice = c.cfg.Voice
		}
		if voice == "" {
			const reason = "no voice or voice reference configured"
			observe.Logger(ctx).Warn(reason, "peer", "tts")
			return &Error{Service: "TTS", Status: 400, Message: reason}
		}
		payload["voice"] = voice
	}

	adjustSpeed := speed != 1
	if adjustSpeed {
		payload["speed"] = speed
		payload["stream"] = false
	} else {
		payload["stream_format"] = "sse"
	}
	if inst := strings.TrimSpace(reqSpec.Instructions); inst != "" {
		payload["instructions"] = inst
	}
	if reqSpec.Seed != nil {
		payload["seed"] = *reqSpec.Seed
	}

	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	deadline := time.Now().Add(ttsBusyWait)
	var resp *http.Response
	for {
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.cfg.TTSURL+"/audio/speech", bytes.NewReader(bodyBytes))
		if err != nil {
			return err
		}
		req.Header.Set("Content-Type", "application/json")
		setAuth(req, c.cfg.TTSToken)

		resp, err = observe.Do(c.httpClient, req, "tts", "speech")
		if err != nil {
			return err
		}
		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			break
		}
		bErr := readBackendError("TTS", resp)
		_ = resp.Body.Close()
		resp = nil

		isBusy := bErr.Status == http.StatusTooManyRequests || bErr.Status == http.StatusServiceUnavailable
		if !isBusy || time.Now().After(deadline) || ctx.Err() != nil {
			return bErr
		}
		observe.Logger(ctx).Debug("retrying request", "peer", "tts", "delay", ttsBusyPoll)
		if err := sleepCtx(ctx, ttsBusyPoll); err != nil {
			return err
		}
	}
	defer resp.Body.Close()

	contentType := resp.Header.Get("Content-Type")
	ct, params, parseErr := mime.ParseMediaType(contentType)
	if contentType != "" && parseErr != nil {
		return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "malformed TTS Content-Type"}
	}
	// Both playback paths consume mono samples. Never reinterpret interleaved channels as mono.
	for _, channels := range []string{resp.Header.Get("X-Audio-Channels"), params["channels"]} {
		if channels != "" && strings.TrimSpace(channels) != "1" {
			return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "expected mono PCM audio"}
		}
	}
	sampleRate := config.TTSSampleRate
	for _, raw := range []string{resp.Header.Get("X-Audio-Sample-Rate"), params["rate"]} {
		if parsed, err := strconv.Atoi(strings.TrimSpace(raw)); err == nil && parsed > 0 {
			sampleRate = parsed
			break
		}
	}

	deliver := func(pcm []byte) error {
		observe.Logger(ctx).Log(ctx, observe.Trace, "received audio", "from", "tts", "to", "server", "bytes", len(pcm), "sample_rate", sampleRate)
		return onPCM(pcm, sampleRate)
	}
	if adjustSpeed {
		if ct != "audio/pcm" {
			return &Error{Service: "TTS", Status: 502, Message: "expected raw PCM audio"}
		}
		return audio.ReadPCM(resp.Body, deliver)
	}
	if ct != "text/event-stream" {
		return &Error{Service: "TTS", Status: 502, Message: "answered without an event stream"}
	}

	events := newSSEReader(resp.Body)
	sentAudio := false
	for {
		payload, err := events.next()
		if errors.Is(err, io.EOF) {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return &Error{Service: "TTS", Status: 502, Message: "TTS stream ended without finishing"}
		}
		if err != nil {
			return err
		}
		if len(payload) == 0 || string(payload) == doneMarker {
			continue
		}
		var event struct {
			Type  string `json:"type"`
			Error any    `json:"error"`
		}
		if json.Unmarshal(payload, &event) != nil {
			return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "invalid TTS stream event"}
		}
		switch event.Type {
		case "speech.audio.delta":
			// Other event types can use these fields with unrelated schemas.
			var delta struct {
				Audio      string `json:"audio"`
				SampleRate *int   `json:"sample_rate"`
				Channels   *int   `json:"channels"`
			}
			if json.Unmarshal(payload, &delta) != nil {
				return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "invalid TTS audio delta"}
			}
			if delta.Channels != nil && *delta.Channels != 1 {
				return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "expected mono PCM audio"}
			}
			// The first PCM delivery fixes the playback and FFmpeg rates for this sentence.
			if delta.SampleRate != nil {
				rate := *delta.SampleRate
				if rate <= 0 {
					return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "invalid TTS sample rate"}
				}
				if sentAudio && rate != sampleRate {
					return &Error{Service: "TTS", Status: http.StatusBadGateway, Message: "TTS sample rate changed mid-stream"}
				}
				sampleRate = rate
			}
			pcm, decErr := base64.StdEncoding.DecodeString(delta.Audio)
			if decErr != nil {
				return fmt.Errorf("decode tts audio base64: %w", decErr)
			}
			if len(pcm) > 0 {
				if err := deliver(pcm); err != nil {
					return err
				}
				sentAudio = true
			}
		case "speech.audio.error", "error":
			return &Error{Service: "TTS", Status: 500, Message: extractErrorMessage(event.Error)}
		case "speech.audio.done":
			return ctx.Err()
		}
	}
}

func (c *Client) getJSON(ctx context.Context, service, operation, endpoint, token string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	setAuth(req, token)
	resp, err := observe.Do(c.httpClient, req, strings.ToLower(service), operation)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, readBackendError(service, resp)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 4<<20))
}

func setAuth(req *http.Request, token string) {
	if t := strings.TrimSpace(token); t != "" {
		req.Header.Set("Authorization", "Bearer "+t)
	}
}

func readBackendError(service string, resp *http.Response) *Error {
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	msg := strings.TrimSpace(string(raw))
	var parsed map[string]any
	if json.Unmarshal(raw, &parsed) == nil {
		if e, ok := parsed["error"]; ok {
			msg = extractErrorMessage(e)
		}
	}
	if msg == "" {
		msg = http.StatusText(resp.StatusCode)
	}
	return &Error{Service: service, Status: resp.StatusCode, Message: msg}
}

func extractErrorMessage(v any) string {
	switch x := v.(type) {
	case string:
		return x
	case map[string]any:
		if m, ok := x["message"].(string); ok && m != "" {
			return m
		}
		b, _ := json.Marshal(x)
		return string(b)
	default:
		return fmt.Sprintf("%v", v)
	}
}

func sleepCtx(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}
