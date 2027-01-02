package audio

import (
	"bytes"
	"errors"
	"io"
	"math"
	"testing"
	"testing/iotest"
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

func TestReadPCM(t *testing.T) {
	want := []byte{1, 2, 3, 4, 5, 6}
	var got bytes.Buffer
	deliver := func(b []byte) error {
		if len(b)%2 != 0 {
			t.Fatal("split PCM sample")
		}
		got.Write(b)
		return nil
	}
	if err := ReadPCM(iotest.OneByteReader(bytes.NewReader(want)), deliver); err != nil || !bytes.Equal(got.Bytes(), want) {
		t.Fatalf("got %v, error %v", got.Bytes(), err)
	}
	if err := ReadPCM(bytes.NewReader(nil), deliver); err != nil {
		t.Fatal(err)
	}
	if ReadPCM(bytes.NewReader(want[:3]), deliver) == nil {
		t.Fatal("accepted truncated PCM")
	}
	if err := ReadPCM(stalledReader{}, deliver); !errors.Is(err, io.ErrNoProgress) {
		t.Fatalf("stalled reader: %v", err)
	}
}

type stalledReader struct{}

func (stalledReader) Read([]byte) (int, error) { return 0, nil }

func TestNormalizeSpeed(t *testing.T) {
	for _, v := range []float64{math.NaN(), 0.24, 2.01} {
		if _, err := NormalizeSpeed(v); err == nil {
			t.Errorf("accepted %g", v)
		}
	}
	for _, v := range []float64{0, 0.999, 0.99999, 1, 1.0000001, 1.001} {
		if got, err := NormalizeSpeed(v); err != nil || got != 1 {
			t.Errorf("%g: %g %v", v, got, err)
		}
	}
}
