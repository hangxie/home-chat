package audio

import (
	"bytes"
	"errors"
	"io"
)

// Format describes a detected audio container format for STT forwarding.
type Format struct {
	Extension   string
	ContentType string
}

// DetectFormat inspects magic bytes to identify WAV, WebM, Ogg, MP4/M4A, MP3, or FLAC.
func DetectFormat(data []byte) (Format, error) {
	if len(data) < 4 {
		return Format{}, errors.New("audio payload too short")
	}
	if len(data) >= 12 && bytes.Equal(data[0:4], []byte("RIFF")) && bytes.Equal(data[8:12], []byte("WAVE")) {
		return Format{Extension: "wav", ContentType: "audio/wav"}, nil
	}
	if bytes.Equal(data[0:4], []byte{0x1a, 0x45, 0xdf, 0xa3}) {
		return Format{Extension: "webm", ContentType: "audio/webm"}, nil
	}
	if bytes.Equal(data[0:4], []byte("OggS")) {
		return Format{Extension: "ogg", ContentType: "audio/ogg"}, nil
	}
	if len(data) >= 8 && bytes.Equal(data[4:8], []byte("ftyp")) {
		return Format{Extension: "m4a", ContentType: "audio/mp4"}, nil
	}
	if bytes.Equal(data[0:4], []byte("fLaC")) {
		return Format{Extension: "flac", ContentType: "audio/flac"}, nil
	}
	if bytes.Equal(data[0:3], []byte("ID3")) || (data[0] == 0xff && (data[1]&0xe0) == 0xe0) {
		return Format{Extension: "mp3", ContentType: "audio/mpeg"}, nil
	}
	return Format{}, errors.New("unsupported or unrecognized audio container")
}

// NormalizeSpeed validates the requested tempo. Zero selects the default.
func NormalizeSpeed(speed float64) (float64, error) {
	if speed == 0 || (speed >= 0.999 && speed <= 1.001) {
		return 1, nil
	}
	if !(speed >= 0.25 && speed <= 2) {
		return 0, errors.New("speed must be between 0.25 and 2")
	}
	return speed, nil
}

// ReadPCM keeps 16-bit samples intact across arbitrary read boundaries.
// A silent sentence may produce no samples. The callback must consume the bytes before returning.
func ReadPCM(r io.Reader, deliver func([]byte) error) error {
	buf := make([]byte, 16*1024)
	pending := 0
	emptyReads := 0
	for {
		n, err := r.Read(buf[pending:])
		if n == 0 && err == nil {
			emptyReads++
			if emptyReads >= 100 {
				return io.ErrNoProgress
			}
			continue
		}
		emptyReads = 0
		n += pending
		if whole := n &^ 1; whole > 0 {
			if sendErr := deliver(buf[:whole]); sendErr != nil {
				return sendErr
			}
		}
		pending = n % 2
		if pending != 0 {
			buf[0] = buf[n-1]
		}
		if err == io.EOF {
			if pending != 0 {
				return errors.New("incomplete PCM sample")
			}
			return nil
		}
		if err != nil {
			return err
		}
	}
}
