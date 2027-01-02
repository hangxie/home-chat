package audio

import (
	"bytes"
	"errors"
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
