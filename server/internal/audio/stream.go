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

// Stream processes mono PCM through FFmpeg, optionally adjusting tempo and encoding Opus.
type Stream struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stderr bytes.Buffer

	doneCh   chan error
	closeMu  sync.Mutex
	closed   bool
	closeErr error
}

// StreamOptions describes the input PCM and requested output.
type StreamOptions struct {
	SampleRate int
	Speed      float64
	Opus       bool
}

// StartStream emits complete Ogg pages or sample-aligned PCM as audio arrives.
// The callback must consume or copy each slice before returning.
func StartStream(ctx context.Context, ffmpegPath string, opts StreamOptions, emit func([]byte) error) (*Stream, error) {
	if ffmpegPath == "" {
		return nil, errors.New("ffmpeg is not available")
	}
	if emit == nil {
		return nil, errors.New("missing audio callback")
	}
	speed, err := NormalizeSpeed(opts.Speed)
	if err != nil {
		return nil, err
	}
	sampleRate := opts.SampleRate
	if sampleRate <= 0 {
		sampleRate = 24000
	}

	args := []string{
		"-hide_banner",
		"-loglevel", "error",
		"-f", "s16le",
		"-ar", strconv.Itoa(sampleRate),
		"-ac", "1",
		"-probesize", "32", "-analyzeduration", "1",
		"-i", "pipe:0",
	}
	if speed != 1 {
		// Each atempo filter supports a minimum factor of 0.5.
		filter := ""
		if speed < 0.5 {
			filter = "atempo=0.5,"
			speed *= 2
		}
		args = append(args, "-af", filter+"atempo="+strconv.FormatFloat(speed, 'f', -1, 64))
	}
	read := ReadPCM
	format := "s16le"
	if opts.Opus {
		read = readOggPages
		format = "ogg"
		args = append(args, "-c:a", "libopus", "-b:a", "32k", "-application", "voip",
			"-frame_duration", "20", "-page_duration", "50000")
	}
	args = append(args, "-flush_packets", "1", "-f", format, "pipe:1")
	cmd := exec.CommandContext(ctx, ffmpegPath, args...)

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, fmt.Errorf("ffmpeg stdin pipe: %w", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("ffmpeg stdout pipe: %w", err)
	}

	s := &Stream{
		cmd:    cmd,
		stdin:  stdin,
		doneCh: make(chan error, 1),
	}
	cmd.Stderr = &s.stderr

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("start ffmpeg audio processor: %w", err)
	}

	go func() {
		readErr := read(stdout, emit)
		if readErr != nil {
			// The audio consumer stopped. Unblock both pipes before waiting.
			_ = stdout.Close()
			_ = cmd.Process.Kill()
		}
		waitErr := cmd.Wait()
		if err := ctx.Err(); err != nil {
			s.doneCh <- err
			return
		}
		if readErr != nil {
			s.doneCh <- readErr
			return
		}
		if waitErr != nil {
			msg := bytes.TrimSpace(s.stderr.Bytes())
			if len(msg) > 0 {
				s.doneCh <- fmt.Errorf("ffmpeg audio processor failed: %w: %s", waitErr, string(msg))
			} else {
				s.doneCh <- fmt.Errorf("ffmpeg audio processor failed: %w", waitErr)
			}
			return
		}
		s.doneCh <- nil
	}()

	return s, nil
}

// Write feeds raw 16-bit LE mono PCM bytes into the audio processor.
func (s *Stream) Write(pcm []byte) error {
	if len(pcm) == 0 {
		return nil
	}
	_, err := s.stdin.Write(pcm)
	if err != nil {
		// A failed processor can close stdin before the caller finishes writing.
		if closeErr := s.Close(); closeErr != nil {
			return fmt.Errorf("%w (stdin: %w)", closeErr, err)
		}
		return fmt.Errorf("write ffmpeg stdin: %w", err)
	}
	return nil
}

// Close flushes remaining PCM frames, waits for all trailing audio to be emitted,
// and reaps the ffmpeg subprocess. Safe to call multiple times.
func (s *Stream) Close() error {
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
