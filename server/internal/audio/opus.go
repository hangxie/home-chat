package audio

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"strconv"
	"sync"
)

// OpusStream encodes streaming 16-bit LE mono PCM into low-latency whole Ogg Opus
// pages (~50 ms page latency at 32 kbps) via an ffmpeg subprocess, keeping the Go
// binary pure-Go (CGO_ENABLED=0).
type OpusStream struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stderr bytes.Buffer

	doneCh   chan error
	closeMu  sync.Mutex
	closed   bool
	closeErr error
}

// StartOpusStream launches a streaming PCM -> Ogg Opus encoder and invokes onPage
// for each complete Ogg page emitted.
func StartOpusStream(
	ctx context.Context,
	ffmpegPath string,
	sampleRate int,
	onPage func(page []byte) error,
) (*OpusStream, error) {
	if ffmpegPath == "" {
		return nil, errors.New("ffmpeg is not available for Opus encoding")
	}
	if sampleRate <= 0 {
		sampleRate = 24000
	}

	args := []string{
		"-hide_banner",
		"-loglevel", "error",
		"-f", "s16le",
		"-ar", strconv.Itoa(sampleRate),
		"-ac", "1",
		"-i", "pipe:0",
		"-c:a", "libopus",
		"-b:a", "32k",
		"-application", "voip",
		"-frame_duration", "20",
		"-page_duration", "50000",
		"-flush_packets", "1",
		"-f", "ogg",
		"pipe:1",
	}
	cmd := exec.CommandContext(ctx, ffmpegPath, args...)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("opus stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("opus stdout pipe: %w", err)
	}

	s := &OpusStream{
		cmd:    cmd,
		stdin:  stdin,
		doneCh: make(chan error, 1),
	}
	cmd.Stderr = &s.stderr

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("start ffmpeg opus encoder: %w", err)
	}

	go func() {
		readErr := readOggPages(stdout, onPage)
		if readErr != nil {
			// The page consumer stopped. Unblock both pipes before waiting.
			_ = stdout.Close()
			_ = cmd.Process.Kill()
		}
		waitErr := cmd.Wait()
		if readErr != nil {
			s.doneCh <- readErr
			return
		}
		if waitErr != nil && ctx.Err() == nil {
			msg := bytes.TrimSpace(s.stderr.Bytes())
			if len(msg) > 0 {
				s.doneCh <- fmt.Errorf("ffmpeg opus encoder failed: %w: %s", waitErr, string(msg))
			} else {
				s.doneCh <- fmt.Errorf("ffmpeg opus encoder failed: %w", waitErr)
			}
			return
		}
		s.doneCh <- ctx.Err()
	}()

	return s, nil
}

// Write feeds raw 16-bit LE mono PCM bytes into the encoder.
func (s *OpusStream) Write(pcm []byte) error {
	if len(pcm) == 0 {
		return nil
	}
	_, err := s.stdin.Write(pcm)
	return err
}

// Close flushes remaining PCM frames, waits for all trailing Ogg pages to be emitted,
// and reaps the ffmpeg subprocess. Safe to call multiple times.
func (s *OpusStream) Close() error {
	s.closeMu.Lock()
	defer s.closeMu.Unlock()
	if s.closed {
		return s.closeErr
	}
	s.closed = true
	_ = s.stdin.Close()
	s.closeErr = <-s.doneCh
	return s.closeErr
}

// readOggPages reads complete Ogg pages (magic "OggS" + 27-byte header + lacing table + body)
// from r and passes each page to onPage as soon as it arrives.
func readOggPages(r io.Reader, onPage func([]byte) error) error {
	br := bufio.NewReaderSize(r, 8192)
	var header [27]byte
	for {
		_, err := io.ReadFull(br, header[:])
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("read ogg header: %w", err)
		}
		if !bytes.Equal(header[0:4], []byte("OggS")) {
			return fmt.Errorf("invalid ogg page magic: %q", header[0:4])
		}
		segCount := int(header[26])
		lacing := make([]byte, segCount)
		if _, err := io.ReadFull(br, lacing); err != nil {
			return fmt.Errorf("read ogg lacing table: %w", err)
		}
		bodyLen := 0
		for _, n := range lacing {
			bodyLen += int(n)
		}
		page := make([]byte, 27+segCount+bodyLen)
		copy(page[0:27], header[:])
		copy(page[27:27+segCount], lacing)
		if _, err := io.ReadFull(br, page[27+segCount:]); err != nil {
			return fmt.Errorf("read ogg page body: %w", err)
		}
		if err := onPage(page); err != nil {
			return err
		}
	}
}
