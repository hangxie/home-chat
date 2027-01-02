package backend

import (
	"io"
	"strings"
	"testing"
	"testing/iotest"
)

func TestSSEEventBoundaries(t *testing.T) {
	input := "data: one\r\ndata: two\r\n\r\ndata: three\r\rdata: unfinished\n"
	events := newSSEReader(iotest.OneByteReader(strings.NewReader(input)))
	for _, want := range []string{"one\ntwo", "three"} {
		got, err := events.next()
		if err != nil || string(got) != want {
			t.Fatalf("got %q, %v, want %q", got, err, want)
		}
	}
	if got, err := events.next(); err != io.EOF {
		t.Fatalf("unfinished event: got %q, %v", got, err)
	}
}

func TestSSELargeEvent(t *testing.T) {
	want := strings.Repeat("a", 128*1024)
	events := newSSEReader(strings.NewReader("data: " + want + "\n\n"))
	got, err := events.next()
	if err != nil || string(got) != want {
		t.Fatalf("received %d bytes, %v", len(got), err)
	}
}

func TestSSELeadingBOM(t *testing.T) {
	input := "\ufeffdata: first\n\n\ufeffdata: ignored\n\ndata: \ufeffkept\n\n"
	events := newSSEReader(iotest.OneByteReader(strings.NewReader(input)))
	for _, want := range []string{"first", "\ufeffkept"} {
		got, err := events.next()
		if err != nil || string(got) != want {
			t.Fatalf("got %q, %v, want %q", got, err, want)
		}
	}
}

func TestSSELimits(t *testing.T) {
	for _, tc := range []struct {
		name, input string
		want        error
	}{
		{"unterminated line", strings.Repeat("x", maxSSEBytes+1), errSSELineTooLong},
		{"oversized line", "data:" + strings.Repeat("x", maxSSEBytes-4) + "\n\n", errSSELineTooLong},
		{"unterminated event", strings.Repeat("data:"+strings.Repeat("x", 1023)+"\n", maxSSEBytes/1024+1), errSSEEventTooLarge},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := newSSEReader(strings.NewReader(tc.input)).next(); err != tc.want {
				t.Fatalf("got %v, want %v", err, tc.want)
			}
		})
	}
	input := "data:" + strings.Repeat("x", maxSSEBytes-5) + "\r\ndata:1234\r\n\r\ndata: ok\n\n"
	events := newSSEReader(strings.NewReader(input))
	if got, err := events.next(); err != nil || len(got) != maxSSEBytes {
		t.Fatalf("boundary event: %d bytes, %v", len(got), err)
	}
	if got, err := events.next(); err != nil || string(got) != "ok" {
		t.Fatalf("next event: %q, %v", got, err)
	}
}
