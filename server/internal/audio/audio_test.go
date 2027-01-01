package audio

import (
	"bytes"
	"context"
	"errors"
	"os/exec"
	"testing"
	"time"
)

func TestDetectFormat(t *testing.T) {
	cases := []struct {
		name string
		data []byte
		ext  string
		ok   bool
	}{
		{"wav", []byte("RIFF\x24\x00\x00\x00WAVEfmt "), "wav", true},
		{"webm", []byte{0x1a, 0x45, 0xdf, 0xa3, 0x01, 0x02}, "webm", true},
		{"ogg", []byte("OggS\x00\x02\x00\x00"), "ogg", true},
		{"m4a", []byte("\x00\x00\x00\x20ftypM4A "), "m4a", true},
		{"flac", []byte("fLaC\x00\x00\x00\x22"), "flac", true},
		{"mp3", []byte("ID3\x03\x00\x00"), "mp3", true},
		{"bad", []byte("not-audio-at-all"), "", false},
	}
	for _, tc := range cases {
		f, err := DetectFormat(tc.data)
		if tc.ok && err != nil {
			t.Errorf("%s: unexpected error: %v", tc.name, err)
		}
		if !tc.ok && err == nil {
			t.Errorf("%s: expected error, got %+v", tc.name, f)
		}
		if tc.ok && f.Extension != tc.ext {
			t.Errorf("%s: ext=%q, want %q", tc.name, f.Extension, tc.ext)
		}
	}
}

func TestOpusStreamProducesOggPages(t *testing.T) {
	ffmpegPath, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg not installed in PATH")
	}

	var pages [][]byte
	stream, err := StartOpusStream(context.Background(), ffmpegPath, 24000, func(page []byte) error {
		pages = append(pages, append([]byte(nil), page...))
		return nil
	})
	if err != nil {
		t.Fatalf("StartOpusStream: %v", err)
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
	stream, err := StartOpusStream(ctx, path, 24000, func([]byte) error { return stopped })
	if err != nil {
		t.Fatal(err)
	}
	_ = stream.Write(make([]byte, 8<<20))
	if err := stream.Close(); err != stopped || ctx.Err() != nil {
		t.Fatalf("close %v, context %v", err, ctx.Err())
	}
}
