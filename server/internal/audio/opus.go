package audio

import (
	"github.com/thesyncim/gopus"
	"github.com/thesyncim/gopus/container/ogg"
)

const oggRate = 48000

// gopus serializes a complete Ogg page in each Write.
type pageWriter func([]byte) error

func (emit pageWriter) Write(page []byte) (int, error) {
	if err := emit(page); err != nil {
		return 0, err
	}
	return len(page), nil
}

type opusStream struct {
	encoder     *gopus.Encoder
	writer      *ogg.Writer
	frame       []int16
	used, scale int
	packet      [1500]byte
	// Other input rates (e.g. 22050 Hz) need conversion to an Opus rate.
	sourceRate, phase int
	previous          int16
	havePrevious      bool
}

func newOpusStream(rate int, emit pageWriter) (*opusStream, error) {
	o := &opusStream{}
	switch rate {
	case 8000, 12000, 16000, 24000, 48000:
	default:
		o.sourceRate = rate
		rate = oggRate
	}
	enc, err := gopus.NewEncoder(gopus.EncoderConfig{SampleRate: rate, Channels: 1, Application: gopus.ApplicationVoIP})
	if err != nil {
		return nil, err
	}
	if err = enc.SetBitrate(32000); err != nil {
		return nil, err
	}
	o.encoder = enc
	o.frame = make([]int16, rate/50) // 20 ms
	o.scale = oggRate / rate
	// The writer emits OpusHead and OpusTags during construction. Send both
	// with the first packet so a delivery always includes playable audio.
	var headers []byte
	pages := pageWriter(func(page []byte) error {
		if o.writer == nil {
			headers = append(headers, page...)
			return nil
		}
		if len(headers) > 0 {
			page = append(headers, page...)
			headers = nil
		}
		return emit(page)
	})
	o.writer, err = ogg.NewWriterWithConfig(pages, ogg.WriterConfig{
		SampleRate: uint32(rate), Channels: 1, PreSkip: uint16(enc.Lookahead() * o.scale),
	})
	if err != nil {
		return nil, err
	}
	return o, nil
}

func (o *opusStream) write(samples []int16) error {
	if o.sourceRate != 0 {
		for _, x := range samples {
			if o.havePrevious {
				if err := o.interpolate(x); err != nil {
					return err
				}
			}
			o.previous = x
			o.havePrevious = true
		}
		return nil
	}
	for len(samples) > 0 {
		n := copy(o.frame[o.used:], samples)
		samples = samples[n:]
		o.used += n
		if o.used == len(o.frame) {
			if err := o.encode(o.used, false); err != nil {
				return err
			}
		}
	}
	return nil
}

// Keep a rational phase across writes so conversion never drifts at chunk boundaries.
func (o *opusStream) interpolate(next int16) error {
	for o.phase < oggRate {
		o.frame[o.used] = int16((int(o.previous)*(oggRate-o.phase) + int(next)*o.phase) / oggRate)
		o.used++
		if o.used == len(o.frame) {
			if err := o.encode(o.used, false); err != nil {
				return err
			}
		}
		o.phase += o.sourceRate
	}
	o.phase -= oggRate
	return nil
}

func (o *opusStream) encode(samples int, final bool) error {
	n, err := o.encoder.EncodeInt16(o.frame, o.packet[:])
	if err != nil {
		return err
	}
	o.used = 0
	if final {
		return o.writer.WriteFinalPacket(o.packet[:n], samples*o.scale)
	}
	return o.writer.WritePacket(o.packet[:n], samples*o.scale)
}

func (o *opusStream) close() error {
	if o.havePrevious {
		if err := o.interpolate(o.previous); err != nil {
			return err
		}
	}
	// Drain encoder delay. Count the pre-skip, but exclude zero padding from
	// the final granule position, which Ogg measures in 48 kHz samples.
	remaining := o.used + o.encoder.Lookahead()
	clear(o.frame[o.used:])
	if remaining > len(o.frame) {
		if err := o.encode(len(o.frame), false); err != nil {
			return err
		}
		remaining -= len(o.frame)
		clear(o.frame)
	}
	return o.encode(remaining, true)
}
