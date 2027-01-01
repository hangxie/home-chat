package turn

import (
	"regexp"
	"strings"
	"unicode"
)

const (
	firstChunkChars = 12
	maxChunkChars   = 150
	minSpokenChars  = 2
)

var (
	mdLinkRe    = regexp.MustCompile(`\[([^\]]+)\]\([^)]+\)`)
	mdURLRe     = regexp.MustCompile(`https?://\S+`)
	mdHeadingRe = regexp.MustCompile(`(?m)^\s*#{1,6}\s+`)
	mdBulletRe  = regexp.MustCompile(`(?m)^\s*(?:[-*+]|\d+\.)\s+`)
	mdSymbolsRe = regexp.MustCompile("[*_`~#|>]")
	multiSpace  = regexp.MustCompile(`[ \t]{2,}`)
)

// Spoken strips Markdown links, bare URLs, headings/bullets, formatting symbols,
// and emoji/pictographs so TTS speaks clean prose.
func Spoken(text string) string {
	s := mdLinkRe.ReplaceAllString(text, "$1")
	s = mdURLRe.ReplaceAllString(s, "")
	s = mdHeadingRe.ReplaceAllString(s, "")
	s = mdBulletRe.ReplaceAllString(s, "")
	s = mdSymbolsRe.ReplaceAllString(s, "")

	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if isEmojiRune(r) {
			continue
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(multiSpace.ReplaceAllString(b.String(), " "))
}

func isEmojiRune(r rune) bool {
	return (r >= 0x1F300 && r <= 0x1FAFF) ||
		(r >= 0x2600 && r <= 0x27BF) ||
		(r >= 0xFE00 && r <= 0xFE0F) ||
		r == 0x200D
}

// Chunker splits streamed LLM text into sentence-level chunks for low-latency TTS.
type Chunker struct {
	buf   []rune
	first bool
}

// NewChunker creates a Chunker ready for a new turn.
func NewChunker() *Chunker {
	return &Chunker{first: true}
}

// Feed appends streamed delta text and returns any completed spoken chunks.
// Pass final=true after the LLM finishes to flush remaining buffered text.
func (c *Chunker) Feed(delta string, final bool) []string {
	if delta != "" {
		c.buf = append(c.buf, []rune(delta)...)
	}

	var out []string
	start := 0
	i := 0
	for i < len(c.buf) {
		r := c.buf[i]
		length := i + 1 - start
		limit := maxChunkChars
		if c.first {
			limit = firstChunkChars
		}
		cut := isHardStop(r) ||
			(isSoftStop(r) && i+1 < len(c.buf) && unicode.IsSpace(c.buf[i+1])) ||
			(isPause(r) && length >= limit && pauseBoundary(c.buf, i))

		if cut {
			end := i + 1
			for end < len(c.buf) && isTrailing(c.buf[end]) {
				end++
			}
			if end == len(c.buf) && !final {
				break
			}
			spoken := Spoken(string(c.buf[start:end]))
			if len([]rune(spoken)) >= minSpokenChars {
				out = append(out, spoken)
				start = end
				c.first = false
			}
			i = end
		} else {
			i++
		}
	}

	if start > 0 {
		c.buf = append(c.buf[:0], c.buf[start:]...)
	}
	if final {
		if spoken := Spoken(string(c.buf)); spoken != "" {
			out = append(out, spoken)
		}
		c.buf = c.buf[:0]
	}
	return out
}

func isHardStop(r rune) bool {
	switch r {
	case '。', '！', '？', '；', '…', '\n':
		return true
	}
	return false
}

func isSoftStop(r rune) bool {
	switch r {
	case '.', '!', '?', ';':
		return true
	}
	return false
}

func isPause(r rune) bool {
	switch r {
	case '，', ',', '、', '：', ':':
		return true
	}
	return false
}

// Wait for lookahead across streamed deltas before splitting a number or URL.
func pauseBoundary(buf []rune, i int) bool {
	if i+1 == len(buf) {
		return false
	}
	if buf[i] == ':' && buf[i+1] == '/' {
		return false
	}
	if i > 0 && unicode.IsDigit(buf[i-1]) && unicode.IsDigit(buf[i+1]) {
		return false
	}
	for j := i - 1; j >= 0 && !unicode.IsSpace(buf[j]); j-- {
		if buf[j] == ':' && j+2 < i && buf[j+1] == '/' && buf[j+2] == '/' {
			return false
		}
	}
	return true
}

func isTrailing(r rune) bool {
	if isHardStop(r) || isSoftStop(r) {
		return true
	}
	switch r {
	case '"', '\'', ')', ']', '”', '’', '」', '』', '）', '】', '》':
		return true
	}
	return false
}
