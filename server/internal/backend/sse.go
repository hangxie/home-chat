package backend

import (
	"bufio"
	"bytes"
	"errors"
	"io"
)

const (
	maxSSEBytes = 4 << 20
	doneMarker  = "[DONE]"
)

var (
	errSSELineTooLong   = errors.New("SSE line exceeds 4 MiB")
	errSSEEventTooLarge = errors.New("SSE event data exceeds 4 MiB")
)

// sseReader collects the data fields of each blank-line-delimited event.
type sseReader struct {
	lines     *bufio.Scanner
	data      []byte
	firstLine bool
}

func newSSEReader(r io.Reader) *sseReader {
	lines := bufio.NewScanner(r)
	// Allow for a pending LF from CRLF and the next line terminator.
	lines.Buffer(make([]byte, 32*1024), maxSSEBytes+2)
	// Treat CR, LF and CRLF as single line endings without waiting for a
	// byte after a final CR before dispatching the event.
	afterCR := false
	scanned := 0
	lines.Split(func(data []byte, _ bool) (int, []byte, error) {
		start := 0
		if afterCR && len(data) > 0 && data[0] == '\n' {
			start = 1
		}
		afterCR = false
		// Scanner retains an incomplete line across reads. Search only new bytes.
		offset := start + scanned
		if i := bytes.IndexAny(data[offset:], "\r\n"); i >= 0 {
			end := offset + i
			scanned = 0
			afterCR = data[end] == '\r'
			return end + 1, data[start:end], nil
		}
		scanned = len(data) - start
		if scanned > maxSSEBytes {
			return 0, nil, errSSELineTooLong
		}
		return start, nil, nil
	})
	return &sseReader{lines: lines, firstLine: true}
}

// next returns data valid until the next call. EOF discards an unfinished event.
func (r *sseReader) next() ([]byte, error) {
	r.data = r.data[:0]
	for r.lines.Scan() {
		line := r.lines.Bytes()
		if len(line) > maxSSEBytes {
			return nil, errSSELineTooLong
		}
		if r.firstLine {
			r.firstLine = false
			line = bytes.TrimPrefix(line, []byte("\ufeff"))
		}
		if len(line) == 0 {
			if len(r.data) > 0 {
				return bytes.TrimSpace(r.data), nil
			}
			continue
		}
		field, value, _ := bytes.Cut(line, []byte(":"))
		if bytes.Equal(field, []byte("data")) {
			value = bytes.TrimPrefix(value, []byte(" "))
			// The previous field's trailing newline now separates two data fields.
			if len(r.data)+len(value) > maxSSEBytes {
				return nil, errSSEEventTooLarge
			}
			r.data = append(r.data, value...)
			r.data = append(r.data, '\n')
		}
	}
	if err := r.lines.Err(); err != nil {
		if errors.Is(err, bufio.ErrTooLong) {
			return nil, errSSELineTooLong
		}
		return nil, err
	}
	return nil, io.EOF
}
