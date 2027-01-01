package turn

import (
	"testing"

	"github.com/hangxie/home-chat/server/internal/backend"
)

func TestReplyLanguagePriority(t *testing.T) {
	tests := []struct {
		text, detected, want string
	}{
		{"こんにちは世界", "chinese", "japanese"},
		{"안녕하세요", "en", "korean"},
		{"今天天气不错", "english", "chinese"},
		{"Hello there", "en", "english"},
		{"Bonjour", "fr", "french"},
	}
	for _, tc := range tests {
		if got := ReplyLanguage(tc.text, tc.detected); got != tc.want {
			t.Errorf("ReplyLanguage(%q, %q) = %q, want %q", tc.text, tc.detected, got, tc.want)
		}
	}
}

func TestKeptMessageCountAlignsToUser(t *testing.T) {
	past := []backend.Message{
		{Role: "user", Content: "u1"},
		{Role: "assistant", Content: "a1"},
		{Role: "assistant", Content: "a1b"},
		{Role: "user", Content: "u2"},
		{Role: "assistant", Content: "a2"},
	}
	// len=5, keep=4 -> start=1 (assistant), advances to index 3 (user) -> keeps 2.
	if got := KeptMessageCount(past); got != 2 {
		t.Fatalf("KeptMessageCount() = %d, want 2", got)
	}
}
