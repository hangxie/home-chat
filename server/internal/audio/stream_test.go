package audio

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestOpusStreamProducesOggPages(t *testing.T) {
	ffmpegPath, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg not installed in PATH")
	}

	var pages [][]byte
	stream, err := StartStream(context.Background(), ffmpegPath, StreamOptions{SampleRate: 24000, Speed: 1, Opus: true}, func(page []byte) error {
		pages = append(pages, append([]byte(nil), page...))
		return nil
	})
	if err != nil {
		t.Fatalf("StartStream: %v", err)
	}

	// Feed 0.5 seconds of 24 kHz 16-bit mono PCM (24,000 bytes) in 4 chunks.
	pcm := make([]byte, 6000)
	for range 4 {
		if err := stream.Write(pcm); err != nil {
			t.Fatalf("Write: %v", err)
		}
	}
	if err := stream.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	if len(pages) < 3 {
		t.Fatalf("expected multiple streamed Ogg pages, got %d", len(pages))
	}
	var all bytes.Buffer
	for i, p := range pages {
		if !bytes.HasPrefix(p, []byte("OggS")) {
			t.Fatalf("page %d missing OggS magic", i)
		}
		all.Write(p)
	}
	if !bytes.Contains(all.Bytes(), []byte("OpusHead")) {
		t.Fatalf("encoded Ogg stream missing OpusHead")
	}
}

func TestOpusConsumerFailure(t *testing.T) {
	path, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg unavailable")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	stopped := errors.New("consumer stopped")
	stream, err := StartStream(ctx, path, StreamOptions{SampleRate: 24000, Speed: 1, Opus: true}, func([]byte) error { return stopped })
	if err != nil {
		t.Fatal(err)
	}
	_ = stream.Write(make([]byte, 8<<20))
	if err := stream.Close(); err != stopped || ctx.Err() != nil {
		t.Fatalf("close %v, context %v", err, ctx.Err())
	}
}

func TestStreamingTempo(t *testing.T) {
	path, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg unavailable")
	}
	const rate = 24000
	pcm := make([]byte, 2*rate)
	for i := range rate {
		sample := int16(10000 * math.Sin(2*math.Pi*440*float64(i)/rate))
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(sample))
	}
	for _, speed := range []float64{0.25, 0.8, 1.5, 2} {
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		var out bytes.Buffer
		first := make(chan struct{}, 1)
		stream, err := StartStream(ctx, path, StreamOptions{SampleRate: rate, Speed: speed}, func(b []byte) error {
			if out.Len() == 0 {
				first <- struct{}{}
			}
			out.Write(b)
			return nil
		})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		if err := stream.Write(pcm); err != nil {
			cancel()
			t.Fatal(err)
		}
		select {
		case <-first:
		case <-ctx.Done():
			cancel()
			t.Fatalf("speed %g buffered all audio until EOF", speed)
		}
		err = stream.Close()
		cancel()
		if err != nil {
			t.Fatal(err)
		}
		seconds := float64(out.Len()) / (2 * rate)
		if math.Abs(seconds*speed-1) > 0.08 {
			t.Errorf("speed %g produced %.3f seconds", speed, seconds)
		}
		crossings := 0
		for data := out.Bytes(); len(data) >= 4; data = data[2:] {
			if int16(binary.LittleEndian.Uint16(data)) < 0 && int16(binary.LittleEndian.Uint16(data[2:])) >= 0 {
				crossings++
			}
		}
		if hz := float64(crossings) / seconds; math.Abs(hz-440) > 10 {
			t.Errorf("speed %g shifted pitch to %.1f Hz", speed, hz)
		}
	}
}

func TestPCMProcessorFailure(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ffmpeg")
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho 'No such filter: atempo' >&2\nexit 1\n"), 0700); err != nil {
		t.Fatal(err)
	}
	stream, err := StartStream(t.Context(), path, StreamOptions{Speed: 0.8}, func([]byte) error { return errors.New("unexpected audio") })
	if err != nil {
		t.Fatal(err)
	}
	if err := stream.Close(); err == nil || !strings.Contains(err.Error(), "No such filter: atempo") {
		t.Fatalf("missing ffmpeg error: %v", err)
	}
}

func TestPCMProcessorCancellation(t *testing.T) {
	path, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg unavailable")
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	stream, err := StartStream(ctx, path, StreamOptions{Speed: 0.8}, func([]byte) error { return errors.New("unexpected audio") })
	if err != nil {
		t.Fatal(err)
	}
	cancel()
	if err := stream.Close(); !errors.Is(err, context.Canceled) {
		t.Fatalf("close: %v", err)
	}
}

func TestStartStreamRequiresCallback(t *testing.T) {
	if _, err := StartStream(t.Context(), "ffmpeg", StreamOptions{}, nil); err == nil || !strings.Contains(err.Error(), "callback") {
		t.Fatalf("expected missing callback error, got %v", err)
	}
}

func TestStartStreamRejectsInvalidSpeed(t *testing.T) {
	for _, speed := range []float64{0.1, 3, math.NaN()} {
		_, err := StartStream(t.Context(), "missing-ffmpeg", StreamOptions{Speed: speed}, func([]byte) error { return nil })
		if err == nil || !strings.Contains(err.Error(), "speed must be between") {
			t.Errorf("speed %g: %v", speed, err)
		}
	}
}

func TestStreamWritePreservesBothErrors(t *testing.T) {
	reader, writer := io.Pipe()
	writeErr := errors.New("write failed")
	processorErr := errors.New("processor failed")
	reader.CloseWithError(writeErr)
	s := &Stream{stdin: writer, doneCh: make(chan error, 1)}
	s.doneCh <- processorErr
	err := s.Write([]byte{0, 0})
	if !errors.Is(err, writeErr) || !errors.Is(err, processorErr) {
		t.Fatalf("expected write and processor failures, got %v", err)
	}
	if err.Error() != "processor failed (stdin: write failed)" {
		t.Fatalf("unexpected diagnostic: %v", err)
	}
}

func TestStreamWriteStdinFailure(t *testing.T) {
	reader, writer := io.Pipe()
	reader.Close()
	s := &Stream{stdin: writer, doneCh: make(chan error, 1)}
	s.doneCh <- nil
	err := s.Write([]byte{0, 0})
	if !errors.Is(err, io.ErrClosedPipe) || !strings.Contains(err.Error(), "ffmpeg stdin") {
		t.Fatalf("missing stdin context or cause: %v", err)
	}
}
