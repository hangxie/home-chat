package audio

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"slices"
	"strings"
	"testing"

	"github.com/thesyncim/gopus/container/ogg"
)

func tone(rate, count int) []byte {
	pcm := make([]byte, 2*count)
	for i := range count {
		sample := int16(10000 * math.Sin(2*math.Pi*440*float64(i)/float64(rate)))
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(sample))
	}
	return pcm
}

func processAudio(t *testing.T, opts StreamOptions, pcm []byte, size int) []byte {
	t.Helper()
	var out bytes.Buffer
	stream, err := StartStream(t.Context(), opts, func(b []byte) error {
		if opts.Opus && !bytes.HasPrefix(b, []byte("OggS")) {
			t.Fatal("incomplete Ogg page")
		}
		if !opts.Opus && len(b)%2 != 0 {
			t.Fatal("split sample")
		}
		out.Write(b)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	for len(pcm) > 0 {
		n := min(len(pcm), size)
		if err := stream.Write(pcm[:n]); err != nil {
			t.Fatal(err)
		}
		pcm = pcm[n:]
	}
	if err := stream.Close(); err != nil {
		t.Fatal(err)
	}
	length := out.Len()
	if err := stream.Close(); err != nil || out.Len() != length {
		t.Fatal("second close changed output")
	}
	return out.Bytes()
}

func TestStreamingTempo(t *testing.T) {
	const rate = 24000
	pcm := tone(rate, rate)
	for _, speed := range []float64{0.25, 0.5, 0.8, 1, 1.5, 2} {
		opts := StreamOptions{SampleRate: rate, Speed: speed}
		data := processAudio(t, opts, pcm, 731)
		if len(data) != int(2*rate/speed) {
			t.Errorf("speed %g: %d bytes", speed, len(data))
		}
		if speed == 1 && !bytes.Equal(data, pcm) {
			t.Fatal("PCM changed at 1x")
		}
		if whole := processAudio(t, opts, pcm, len(pcm)); !bytes.Equal(data, whole) {
			t.Errorf("speed %g depends on write boundaries", speed)
		}
		crossings := 0
		for i := 2; i < len(data); i += 2 {
			if int16(binary.LittleEndian.Uint16(data[i-2:])) < 0 && int16(binary.LittleEndian.Uint16(data[i:])) >= 0 {
				crossings++
			}
		}
		if hz := float64(crossings) * speed; math.Abs(hz-440) > 10 {
			t.Errorf("speed %g: pitch %.1f Hz", speed, hz)
		}
	}
}

func TestOpusGranule(t *testing.T) {
	for _, rate := range []int{8000, 12000, 16000, 22050, 24000, 44100, 48000} {
		for _, n := range []int{1, rate/50 - 1, rate / 50, rate/10 + 7} {
			data := processAudio(t, StreamOptions{SampleRate: rate, Opus: true}, tone(rate, n), 123)
			r, err := ogg.NewReader(bytes.NewReader(data))
			if err != nil {
				t.Fatal(err)
			}
			var last uint64
			for {
				_, pos, err := r.ReadPacket()
				if err == io.EOF {
					break
				}
				if err != nil {
					t.Fatalf("rate %d len %d: %v", rate, n, err)
				}
				last = pos
			}
			want := uint64((n*48000+rate-1)/rate) + 312
			if last != want {
				t.Errorf("rate %d len %d: granule %d want %d", rate, n, last, want)
			}
		}
	}
}

func TestStreamLatencyAndCancellation(t *testing.T) {
	for _, opus := range []bool{false, true} {
		for _, speed := range []float64{1, 0.5, 2} {
			ctx, cancel := context.WithCancel(t.Context())
			count := 0
			s, err := StartStream(ctx, StreamOptions{SampleRate: 24000, Opus: opus, Speed: speed}, func(b []byte) error {
				if opus && count == 0 {
					r, err := ogg.NewReader(bytes.NewReader(b))
					if err != nil {
						t.Fatal(err)
					}
					if _, pos, err := r.ReadPacket(); err != nil || pos == 0 {
						t.Fatalf("first delivery missing audio: granule %d, error %v", pos, err)
					}
				}
				count++
				return nil
			})
			if err != nil {
				cancel()
				t.Fatal(err)
			}
			n := 480
			if speed != 1 {
				n = 1440
			}
			err = s.Write(tone(24000, n))
			cancel()
			if err != nil || count == 0 {
				t.Fatalf("opus %v speed %g buffered %d samples: %v", opus, speed, n, err)
			}
			before := count
			if err := s.Close(); !errors.Is(err, context.Canceled) || count != before {
				t.Fatalf("cancel flushed audio: %v", err)
			}
		}
	}
}

func TestTempoBoundedHistory(t *testing.T) {
	const rate = 24000
	block := tone(rate, rate/50)
	for _, speed := range []float64{0.25, 1.15, 2} {
		samples := 0
		s, err := StartStream(t.Context(), StreamOptions{SampleRate: rate, Speed: speed}, func(b []byte) error {
			samples += len(b) / 2
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		initial := cap(s.tempo.input)
		for range 500 {
			if err := s.Write(block); err != nil {
				t.Fatal(err)
			}
		}
		if err := s.Close(); err != nil {
			t.Fatal(err)
		}
		if got := cap(s.tempo.input); got != initial {
			t.Errorf("speed %g: history grew from %d to %d samples", speed, initial, got)
		}
		if want := int(math.Round(10 * rate / speed)); samples != want {
			t.Errorf("speed %g: got %d samples, want %d", speed, samples, want)
		}
	}
}

func TestTempoOddClipWithoutSpareCapacity(t *testing.T) {
	for _, tc := range []struct {
		length int
		speed  float64
	}{{3, 1.2}, {9, 1.05}} {
		var got []int16
		processor := newTempo(24000, tc.speed, func(block []int16) error {
			got = append(got, block...)
			return nil
		})
		// The rounded output length equals the input length. No padding
		// is available beyond the last sample for the first overlap.
		input := make([]int16, tc.length)
		for i := range input {
			input[i] = int16(i + 1)
		}
		processor.input = input
		if err := processor.write(nil, true); err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(got, input) {
			t.Errorf("speed %g: got %v, want %v", tc.speed, got, input)
		}
	}
}

func TestShortPCM(t *testing.T) {
	for _, n := range []int{0, 1, 119, 480, 601, 1199, 1200, 2001, 24001} {
		pcm := make([]byte, 2*n)
		if n > 0 {
			pcm[len(pcm)-1] = 1
		}
		for _, speed := range []float64{0.25, 0.8, 1, 1.5, 2} {
			out := processAudio(t, StreamOptions{SampleRate: 24000, Speed: speed}, pcm, 17)
			if len(out) != 2*int(math.Round(float64(n)/speed)) || n > 0 && out[len(out)-1] != 1 {
				t.Errorf("speed %v, length %d lost tail, output bytes %d", speed, n, len(out))
			}
		}
	}
}

func TestStreamRateBounds(t *testing.T) {
	for _, opus := range []bool{false, true} {
		limit := 192000
		if opus {
			limit = 48000
		}
		for _, rate := range []int{7999, 8000, limit, limit + 1, 96000, 192000} {
			_, err := StartStream(t.Context(), StreamOptions{SampleRate: rate, Opus: opus}, func([]byte) error { return nil })
			if opus && rate > limit && (err == nil || !strings.Contains(err.Error(), "Opus")) {
				t.Errorf("rate %d: missing Opus limit in %v", rate, err)
			}
			if (err == nil) != (rate >= 8000 && rate <= limit) {
				t.Errorf("opus %v, rate %d: %v", opus, rate, err)
			}
		}
	}
}

func TestStreamErrors(t *testing.T) {
	stop := errors.New("consumer stopped")
	for _, opus := range []bool{false, true} {
		opts := StreamOptions{SampleRate: 24000, Speed: 0.8, Opus: opus}
		s, err := StartStream(t.Context(), opts, func(b []byte) error {
			return stop
		})
		if err != nil {
			t.Fatal(err)
		}
		if err = s.Write(make([]byte, 9600)); !errors.Is(err, stop) || !errors.Is(s.Close(), stop) {
			t.Fatalf("consumer failure: %v", err)
		}
	}
	emit := func([]byte) error { return nil }
	for _, speed := range []float64{0.1, 3, math.NaN()} {
		if _, err := StartStream(t.Context(), StreamOptions{SampleRate: 24000, Speed: speed}, emit); err == nil {
			t.Errorf("accepted %g", speed)
		}
	}
	if _, err := StartStream(t.Context(), StreamOptions{SampleRate: 24000}, nil); err == nil {
		t.Fatal("accepted missing callback")
	}
	s, err := StartStream(t.Context(), StreamOptions{SampleRate: 24000}, emit)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Write([]byte{1}); err != nil || s.Close() == nil {
		t.Fatal("expected truncated sample on close")
	}
}

func TestTempoTailTransient(t *testing.T) {
	const rate = 24000
	// End with a 20 ms tone followed by a 10 ms pause at different hop offsets.
	for _, extra := range []int{0, 2, 238, 478, 482} {
		n := rate + rate/50 + extra
		pcm := make([]byte, 2*n)
		copy(pcm[2*(n-rate*30/1000):], tone(rate, rate/50))
		out := processAudio(t, StreamOptions{SampleRate: rate, Speed: 2}, pcm, 731)
		peak := 0
		for i := len(out) - 2*rate/25; i < len(out); i += 2 {
			peak = max(peak, int(int16(binary.LittleEndian.Uint16(out[i:]))))
		}
		if peak < 1000 {
			t.Errorf("%d samples: ending transient lost, peak %d", n, peak)
		}
	}
}

func TestTempoTailProgress(t *testing.T) {
	const rate = 24000
	const hop = rate / 50
	pcm := make([]byte, 2*rate)
	for i := range rate {
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(i))
	}
	for _, speed := range []float64{0.25, 0.5, 0.8, 1.5, 2} {
		out := processAudio(t, StreamOptions{SampleRate: rate, Speed: speed}, pcm, 731)
		prev := 0
		for i := len(out)/2 - 10*hop; i < len(out)/2; i += hop {
			x := int(binary.LittleEndian.Uint16(out[2*i:]))
			if x <= prev {
				t.Errorf("speed %g: stalled at sample %d (%d after %d)", speed, i, x, prev)
				break
			}
			prev = x
		}
	}
}

func BenchmarkSpeech(b *testing.B) {
	pcm := tone(24000, 24000)
	for name, opts := range map[string]StreamOptions{
		"normal": {SampleRate: 24000, Opus: true},
		"slow":   {SampleRate: 24000, Speed: 0.5, Opus: true},
		"fast":   {SampleRate: 24000, Speed: 2, Opus: true},
	} {
		b.Run(name, func(b *testing.B) {
			b.ReportAllocs()
			for b.Loop() {
				s, err := StartStream(b.Context(), opts, func([]byte) error { return nil })
				if err != nil {
					b.Fatal(err)
				}
				if err = s.Write(pcm); err != nil {
					b.Fatal(err)
				}
				if err = s.Close(); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}
