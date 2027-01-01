package turn

import (
	"strings"
	"unicode"

	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
)

var ttsLanguages = map[string]bool{
	"english":    true,
	"chinese":    true,
	"japanese":   true,
	"korean":     true,
	"german":     true,
	"french":     true,
	"russian":    true,
	"portuguese": true,
	"spanish":    true,
	"italian":    true,
}

var languageAliases = map[string]string{
	"en":       "english",
	"zh":       "chinese",
	"mandarin": "chinese",
	"ja":       "japanese",
	"jp":       "japanese",
	"ko":       "korean",
	"de":       "german",
	"fr":       "french",
	"ru":       "russian",
	"pt":       "portuguese",
	"es":       "spanish",
	"it":       "italian",
}

// ReplyLanguage infers reply language from unambiguous script first
// (Kana -> japanese, Hangul -> korean, Han -> chinese), falling back to Whisper's
// detected language.
func ReplyLanguage(text, detected string) string {
	var hasHan bool
	for _, r := range text {
		if (r >= 0x3040 && r <= 0x30FF) || (r >= 0x31F0 && r <= 0x31FF) {
			return "japanese"
		}
		if (r >= 0xAC00 && r <= 0xD7AF) || (r >= 0x1100 && r <= 0x11FF) {
			return "korean"
		}
		if (r >= 0x4E00 && r <= 0x9FFF) || (r >= 0x3400 && r <= 0x4DBF) {
			hasHan = true
		}
	}
	if hasHan {
		return "chinese"
	}
	d := strings.ToLower(strings.TrimSpace(detected))
	if mapped, ok := languageAliases[d]; ok {
		return mapped
	}
	return d
}

// TTSLanguageFor maps a reply language to a supported vLLM-Omni TTS language or "auto".
func TTSLanguageFor(replyLang string) string {
	l := strings.ToLower(strings.TrimSpace(replyLang))
	if ttsLanguages[l] {
		return l
	}
	return "auto"
}

// BuildSystemMessage returns a prefix-cache-stable system message.
func BuildSystemMessage(prompt, defaultPrompt, summary string) string {
	p := strings.TrimSpace(prompt)
	if p == "" {
		p = strings.TrimSpace(defaultPrompt)
	}
	if p == "" {
		p = config.DefaultSystemPrompt
	}
	base := p + "\n" + config.LanguageRule
	if s := strings.TrimSpace(summary); s != "" {
		return base + "\n\n" + config.SummaryHeading + "\n" + s
	}
	return base
}

// BuildUserMessage appends the reply language suffix at the end of the latest user
// message so earlier history stays byte-for-byte cacheable.
func BuildUserMessage(text, language string) string {
	l := strings.TrimSpace(language)
	if l == "" {
		return text
	}
	runes := []rune(l)
	runes[0] = unicode.ToUpper(runes[0])
	return text + "\n\n(Reply in " + string(runes) + ".)"
}

// KeptMessageCount computes how many trailing messages compaction keeps verbatim,
// aligned forward to a user message boundary.
func KeptMessageCount(past []backend.Message) int {
	start := len(past) - config.KeepMessages
	if start < 0 {
		start = 0
	}
	for start < len(past) && past[start].Role != "user" {
		start++
	}
	return len(past) - start
}

// EstimateContextSize returns the reported or byte-estimated context size in tokens.
func EstimateContextSize(messages []backend.Message, reply string, usage *backend.TokenUsage) int {
	if usage != nil {
		return usage.PromptTokens + usage.CompletionTokens
	}
	totalBytes := len(reply)
	for _, m := range messages {
		totalBytes += len(m.Content)
	}
	return totalBytes / config.BytesPerToken
}
