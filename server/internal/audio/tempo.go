package audio

import "math"

// tempo implements waveform similarity overlap-add (WSOLA) for mono speech.
// Full steps emit 20 ms and retain 20 ms for the next crossfade.
// The input clock follows the requested speed, independent of alignment offsets.
type tempo struct {
	speed                  float64
	hop                    int
	input, overlap, output []int16
	base, produced         int64
	emit                   func([]int16) error
}

func newTempo(rate int, speed float64, emit func([]int16) error) *tempo {
	hop := rate / 50
	return &tempo{
		speed: speed, hop: hop, emit: emit,
		input:   make([]int16, 0, 8*hop),
		overlap: make([]int16, hop),
		output:  make([]int16, hop),
	}
}

func (t *tempo) write(samples []int16, final bool) error {
	h := t.hop
	t.input = append(t.input, samples...)
	total := t.base + int64(len(t.input))
	target := int64(math.Round(float64(total) / t.speed))
	// For compression, divide the remaining output into even crossfades
	// of at most 10 ms. Leave at least two windows to cover the final
	// consonant and any trailing pause.
	tailHop := h
	if final && t.speed > 1 {
		left := int(target - t.produced)
		steps := max(2, (left+h/2-1)/(h/2))
		tailHop = (left + steps - 1) / steps
	}
	// Only final writes use short steps. Every non-final step emits a full
	// block, so waiting for more input never strands buffered samples.
	buffered := 0
	for t.produced < target {
		center := int(math.Round(float64(t.produced)*t.speed)) - int(t.base)
		// Wait for the whole search interval and both halves of the window.
		if !final && center+2*h+h/2 > len(t.input) {
			break
		}
		remaining := int(target - t.produced)
		n := h
		if final {
			// Shrink the search window as input runs out. At slow speeds this
			// keeps the source moving instead of replaying the last full window.
			available := len(t.input) - center
			n = min(tailHop, remaining)
			if t.speed < 1 {
				n = min(n, max(1, available/2))
			}
		}
		start := 0
		if n == remaining {
			start = len(t.input) - n
		} else if t.produced != 0 && len(t.input) > 1 {
			end := len(t.input) - 2*n
			start = t.align(min(center, end), end, n)
		}
		for i := range n {
			x := int(t.input[start+i])
			if t.produced != 0 {
				x = (int(t.overlap[i])*(n-1-i) + x*(i+1)) / n
			}
			t.output[buffered] = int16(x)
			buffered++
			if buffered == h {
				if err := t.emit(t.output); err != nil {
					return err
				}
				buffered = 0
			}
		}
		t.produced += int64(n)
		if n < remaining && len(t.input) > 1 {
			// The second half of a short odd clip can be one sample shorter.
			copy(t.overlap[:n], t.input[start+n:])
		}
	}
	if final {
		if buffered > 0 {
			return t.emit(t.output[:buffered])
		}
		return nil
	}
	// Keep two windows of history for the end-of-stream alignment search.
	discard := int(float64(t.produced)*t.speed) - int(t.base) - 2*h
	if discard > 0 {
		t.input = t.input[:copy(t.input, t.input[discard:])]
		t.base += int64(discard)
	}
	return nil
}

// align maximizes normalized cross-correlation within 10 ms of the nominal
// position. Search coarsely first, then refine to single-sample precision.
func (t *tempo) align(center, end, n int) int {
	best := center
	bestScore := -math.MaxFloat64
	score := func(pos, stride int) {
		var dot, xx, yy float64
		window := t.input[pos : pos+n]
		for i := 0; i < n; i += stride {
			x, y := float64(t.overlap[i]), float64(window[i])
			dot += x * y
			xx += x * x
			yy += y * y
		}
		// Prefer nearby matches, including during silence.
		distance := float64(pos-center) / float64(n)
		s := dot/math.Sqrt(1+xx*yy) - 0.1*distance*distance
		if s > bestScore {
			bestScore = s
			best = pos
		}
	}
	// Keep the coarse search near 160 positions across sample rates.
	step := max(1, n/160)
	lo, hi := max(0, center-n/2), min(end, center+n/2)
	for pos := lo; pos <= hi; pos += step {
		score(pos, step)
	}
	if step > 1 {
		coarse := best
		bestScore = -math.MaxFloat64
		for pos := max(lo, coarse-step); pos <= min(hi, coarse+step); pos++ {
			score(pos, 1)
		}
	}
	return best
}
