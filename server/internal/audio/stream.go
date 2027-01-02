package audio

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
)

// StreamOptions describes signed 16-bit little-endian mono input and the requested output.
type StreamOptions struct {
	SampleRate int
	Speed      float64
	Opus       bool
}

// Stream processes one sentence synchronously. Its caller serializes Write and Close.
type Stream struct {
	ctx             context.Context
	tempo           *tempo
	opus            *opusStream
	samples         []int16
	emit            func([]byte) error
	low             byte
	pending, closed bool
	err             error
}

// StartStream emits sample-aligned PCM or complete Ogg pages. The callback
// must consume or copy its argument before returning.
func StartStream(ctx context.Context, opts StreamOptions, emit func([]byte) error) (*Stream, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if emit == nil {
		return nil, errors.New("missing audio callback")
	}
	speed, err := NormalizeSpeed(opts.Speed)
	if err != nil {
		return nil, err
	}
	rate := opts.SampleRate
	if opts.Opus && (rate < 8000 || rate > oggRate) {
		return nil, errors.New("Opus requires an input sample rate between 8000 and 48000 Hz")
	}
	if rate < 8000 || rate > 192000 {
		return nil, errors.New("PCM requires an input sample rate between 8000 and 192000 Hz")
	}
	s := &Stream{ctx: ctx, emit: emit}
	if speed == 1 && !opts.Opus {
		return s, nil
	}
	s.samples = make([]int16, rate/50)
	var output func([]int16) error
	if opts.Opus {
		s.opus, err = newOpusStream(rate, s.deliver)
		if err != nil {
			return nil, err
		}
		output = s.opus.write
	} else {
		pcm := make([]byte, 2*len(s.samples))
		output = func(samples []int16) error {
			for i, x := range samples {
				binary.LittleEndian.PutUint16(pcm[2*i:], uint16(x))
			}
			return s.deliver(pcm[:2*len(samples)])
		}
	}
	if speed != 1 {
		s.tempo = newTempo(rate, speed, output)
	}
	return s, nil
}

func (s *Stream) deliver(b []byte) error {
	if err := s.ctx.Err(); err != nil {
		return err
	}
	return s.emit(b)
}

// Write accepts arbitrary byte boundaries, including a split PCM sample.
func (s *Stream) Write(pcm []byte) error {
	if s.err != nil {
		return s.err
	}
	if s.closed {
		return io.ErrClosedPipe
	}
	if s.pending && len(pcm) > 0 {
		s.pending = false
		if err := s.process([]byte{s.low, pcm[0]}); err != nil {
			s.err = err
			return err
		}
		pcm = pcm[1:]
	}
	if len(pcm)%2 != 0 {
		s.pending = true
		s.low = pcm[len(pcm)-1]
		pcm = pcm[:len(pcm)-1]
	}
	s.err = s.process(pcm)
	return s.err
}

func (s *Stream) process(pcm []byte) error {
	if len(s.samples) == 0 && len(pcm) > 0 {
		return s.deliver(pcm)
	}
	for len(pcm) > 0 {
		if err := s.ctx.Err(); err != nil {
			return err
		}
		block := s.samples[:min(len(s.samples), len(pcm)/2)]
		for i := range block {
			block[i] = int16(binary.LittleEndian.Uint16(pcm[2*i:]))
		}
		var err error
		if s.tempo != nil {
			err = s.tempo.write(block, false)
		} else {
			err = s.opus.write(block)
		}
		if err != nil {
			return err
		}
		pcm = pcm[len(block)*2:]
	}
	return s.ctx.Err()
}

// Close drains the tail once. Failed and cancelled streams discard buffered audio.
func (s *Stream) Close() error {
	if s.closed || s.err != nil {
		return s.err
	}
	s.closed = true
	s.err = s.ctx.Err()
	if s.err == nil && s.pending {
		s.err = errors.New("incomplete PCM sample")
	}
	if s.err == nil && s.tempo != nil {
		s.err = s.tempo.write(nil, true)
	}
	if s.err == nil && s.opus != nil {
		s.err = s.opus.close()
	}
	return s.err
}
