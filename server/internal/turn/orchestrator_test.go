package turn

import (
	"context"
	"errors"
	"math"
	"testing"
	"time"

	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
)

type failingBackend struct{ Backend }

func (failingBackend) Transcribe(context.Context, []byte, string, string) (backend.TranscriptResult, error) {
	return backend.TranscriptResult{}, errors.New("transcription failed")
}
func (failingBackend) StreamChat(_ context.Context, _ backend.ChatRequest, delta func(string) error, _ func(backend.TokenUsage)) error {
	if err := delta("partial"); err != nil {
		return err
	}
	return errors.New("completion failed")
}
func TestTerminalErrors(t *testing.T) {
	o := NewOrchestrator(config.Config{LLMModel: "test"}, failingBackend{})
	for stage, req := range map[string]Request{"stt": {Audio: []byte("OggS")}, "llm": {Text: "hello"}, "protocol": {}} {
		var last map[string]any
		o.RunTurn(t.Context(), req, func(ev map[string]any) error {
			if ev["type"] == "done" {
				t.Errorf("unexpected done on %s failure", stage)
			}
			last = ev
			return nil
		}, nil)
		if last["type"] != "error" || last["stage"] != stage {
			t.Errorf("expected terminal %s error, got %v", stage, last)
		}
	}
}

type modelList struct {
	Backend
	model string
	err   error
}

func (b *modelList) ListModels(context.Context) ([]string, error) { return []string{b.model}, b.err }
func TestModelCacheExpires(t *testing.T) {
	b := &modelList{model: "first"}
	o := NewOrchestrator(config.Config{}, b)
	if o.resolveModel(t.Context(), "") != "first" {
		t.Fatal("missing initial model")
	}
	b.model = "next"
	o.nextModelLookup = time.Time{}
	b.err = context.DeadlineExceeded
	if o.resolveModel(t.Context(), "") != "first" {
		t.Fatal("lost last good model on discovery failure")
	}
	b.err = nil
	if o.resolveModel(t.Context(), "") != "first" {
		t.Fatal("retried discovery during failure cooldown")
	}
	o.nextModelLookup = time.Time{}
	if o.resolveModel(t.Context(), "") != "next" {
		t.Fatal("stale model")
	}
}

func TestColdModelDiscoveryRetriesImmediately(t *testing.T) {
	b := &modelList{model: "available", err: context.DeadlineExceeded}
	o := NewOrchestrator(config.Config{}, b)
	if got := o.resolveModel(t.Context(), ""); got != "" {
		t.Fatalf("unexpected model: %s", got)
	}
	b.err = nil
	if got := o.resolveModel(t.Context(), ""); got != "available" {
		t.Fatal("cold start failure blocked retry")
	}
}

func TestInvalidSpeedBeforeTranscription(t *testing.T) {
	o := NewOrchestrator(config.Config{}, nil)
	for _, speed := range []float64{math.NaN(), 0.24, 2.1} {
		req := Request{Audio: []byte("OggS"), TTS: TTSOverrides{Speed: speed}}
		var events int
		o.RunTurn(t.Context(), req, func(ev map[string]any) error {
			events++
			if ev["type"] != "error" || ev["stage"] != "protocol" {
				t.Errorf("speed %g: %v", speed, ev)
			}
			return nil
		}, nil)
		if events != 1 {
			t.Errorf("speed %g: received %d events", speed, events)
		}
	}
}

type speechBackend struct {
	Backend // Intentionally nil. synthesizeChunk should only call StreamTTS.
	rate    int
}

func (b speechBackend) StreamTTS(_ context.Context, _ backend.TTSRequest, emit func([]byte, int) error) error {
	return emit([]byte{1}, b.rate)
}

func TestFailedSpeechDoesNotStartPlayback(t *testing.T) {
	for _, rate := range []int{4000, 24000, 96000} {
		o := NewOrchestrator(config.Config{}, speechBackend{rate: rate})
		err := o.synthesizeChunk(t.Context(), Request{}, "en", 0, "test", true, "opus", CodecOpus,
			func() { t.Error("recorded first audio") },
			func(map[string]any) error { t.Error("sent metadata"); return nil },
			func(AudioFrame) error { t.Error("sent audio"); return nil })
		if err == nil {
			t.Errorf("accepted invalid rate or truncated sample at %d Hz", rate)
		}
	}
}
