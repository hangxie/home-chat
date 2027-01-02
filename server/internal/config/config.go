package config

import (
	"crypto/rand"
	"encoding/hex"
	"os"
	"os/exec"
	"runtime/debug"
	"strconv"
	"strings"
)

var Version = buildVersion(debug.ReadBuildInfo())

func buildVersion(info *debug.BuildInfo, ok bool) string {
	if !ok || info.Main.Version == "" || info.Main.Version == "(devel)" {
		return "devel"
	}
	return strings.TrimPrefix(info.Main.Version, "v")
}

const (
	DefaultSystemPrompt = "You are a friendly voice assistant in a spoken conversation. " +
		"Reply in the language the user speaks. " +
		"Keep answers brief, one to three short sentences, unless asked for more detail. " +
		"Your words are read aloud, so use plain spoken sentences only: " +
		"no markdown, lists, headings, code, emoji, or URLs. " +
		"Write numbers, units, and symbols the way they are said."

	LanguageRule = "Reply in the language of the user's latest message, whatever language earlier turns used."

	SummaryHeading = "Summary of the earlier conversation:"

	SummaryRequest = "Summarize our conversation so far, with the summary of its earlier part if there is one, " +
		"as notes for yourself, to carry it on later without it: what I told you about myself, " +
		"what we talked about and settled, and anything I asked you to remember or you promised. " +
		"Write plain sentences in the language we mostly used, only the notes, as long as they need to be."

	SummaryMaxTokens = 1024
	KeepMessages     = 4
	BytesPerToken    = 3
	TTSSampleRate    = 24000
)

// Config holds all runtime settings for the standalone HomeChat server.
type Config struct {
	LogLevel   string
	ListenAddr string
	PublicURL  string

	STTURL   string
	STTModel string
	STTToken string

	LLMURL        string
	LLMModel      string
	LLMToken      string
	LLMMaxTokens  int
	ContextTokens int

	TTSURL   string
	TTSModel string
	TTSToken string
	Voice    string

	SystemPrompt string

	// Zitadel OIDC authentication settings.
	OIDCIssuer            string
	OIDCWebClientID       string
	OIDCWebClientSecret   string
	OIDCMobileClientID    string
	OIDCMobileRedirectURI string
	OIDCAudience          string
	SessionSecret         string
	SessionSecretAuto     bool
	TrustProxyAuth        bool
	InsecureCookies       bool

	FFmpegPath     string
	MaxUploadBytes int64
}

// FFmpegAvailable reports whether the configured executable was found.
func (c Config) FFmpegAvailable() bool { return c.FFmpegPath != "" }

// Load reads Config from environment variables (supporting VCHAT_* and CHAT_* aliases).
func Load() Config {
	ffmpegPath := envOr("VCHAT_FFMPEG_PATH", "ffmpeg")
	resolvedFFmpeg, err := exec.LookPath(ffmpegPath)
	if err != nil {
		resolvedFFmpeg = ""
	}

	sessionSecret := strings.TrimSpace(os.Getenv("VCHAT_SESSION_SECRET"))
	sessionSecretAuto := false
	if sessionSecret == "" {
		buf := make([]byte, 32)
		_, _ = rand.Read(buf)
		sessionSecret = hex.EncodeToString(buf)
		sessionSecretAuto = true
	}

	return Config{
		LogLevel:   envAny("info", "VCHAT_LOG_LEVEL", "CHAT_LOG_LEVEL"),
		ListenAddr: envOr("VCHAT_LISTEN_ADDR", ":8080"),
		PublicURL:  strings.TrimRight(strings.TrimSpace(os.Getenv("VCHAT_PUBLIC_URL")), "/"),

		STTURL:   trimTrailingSlash(envAny("http://localhost:5005/v1", "VCHAT_STT_URL", "CHAT_STT_URL")),
		STTModel: envAny("whisper", "VCHAT_STT_MODEL", "CHAT_STT_MODEL"),
		STTToken: envAny("", "VCHAT_STT_TOKEN", "CHAT_STT_TOKEN"),

		LLMURL:        trimTrailingSlash(envAny("http://localhost:8080/v1", "VCHAT_LLM_URL", "CHAT_LLM_URL")),
		LLMModel:      envAny("", "VCHAT_LLM_MODEL", "CHAT_LLM_MODEL"),
		LLMToken:      envAny("", "VCHAT_LLM_TOKEN", "CHAT_LLM_TOKEN"),
		LLMMaxTokens:  envIntAny(512, "VCHAT_LLM_MAX_TOKENS", "CHAT_LLM_MAX_TOKENS"),
		ContextTokens: envIntAny(16384, "VCHAT_CONTEXT_TOKENS", "CHAT_CONTEXT_TOKENS"),

		TTSURL:   trimTrailingSlash(envAny("http://localhost:5004/v1", "VCHAT_TTS_URL", "CHAT_TTS_URL")),
		TTSModel: envAny("tts", "VCHAT_TTS_MODEL", "CHAT_TTS_MODEL"),
		TTSToken: envAny("", "VCHAT_TTS_TOKEN", "CHAT_TTS_TOKEN"),
		Voice:    envAny("", "VCHAT_VOICE", "CHAT_VOICE"),

		SystemPrompt: envAny(DefaultSystemPrompt, "VCHAT_SYSTEM_PROMPT", "CHAT_SYSTEM_PROMPT"),

		OIDCIssuer:            trimTrailingSlash(strings.TrimSpace(os.Getenv("VCHAT_OIDC_ISSUER"))),
		OIDCWebClientID:       strings.TrimSpace(os.Getenv("VCHAT_OIDC_WEB_CLIENT_ID")),
		OIDCWebClientSecret:   strings.TrimSpace(os.Getenv("VCHAT_OIDC_WEB_CLIENT_SECRET")),
		OIDCMobileClientID:    strings.TrimSpace(os.Getenv("VCHAT_OIDC_MOBILE_CLIENT_ID")),
		OIDCMobileRedirectURI: envOr("VCHAT_OIDC_MOBILE_REDIRECT_URI", "com.xiehang.homechat://auth/callback"),
		OIDCAudience:          strings.TrimSpace(os.Getenv("VCHAT_OIDC_AUDIENCE")),
		SessionSecret:         sessionSecret,
		SessionSecretAuto:     sessionSecretAuto,
		TrustProxyAuth:        envBool("VCHAT_TRUST_PROXY_AUTH", false),
		InsecureCookies:       envBool("VCHAT_INSECURE_COOKIES", false),

		FFmpegPath:     resolvedFFmpeg,
		MaxUploadBytes: int64(envIntAny(32*1024*1024, "VCHAT_MAX_UPLOAD_BYTES")),
	}
}

// AuthEnabled returns true when Zitadel OIDC authentication is configured.
func (c Config) AuthEnabled() bool {
	return c.OIDCIssuer != ""
}

func envOr(key, fallback string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return fallback
}

func envAny(fallback string, keys ...string) string {
	for _, k := range keys {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			return v
		}
	}
	return fallback
}

func envIntAny(fallback int, keys ...string) int {
	for _, k := range keys {
		if raw := strings.TrimSpace(os.Getenv(k)); raw != "" {
			if n, err := strconv.Atoi(raw); err == nil && n > 0 {
				return n
			}
		}
	}
	return fallback
}

func envBool(key string, fallback bool) bool {
	raw := strings.TrimSpace(strings.ToLower(os.Getenv(key)))
	switch raw {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	default:
		return fallback
	}
}

func trimTrailingSlash(s string) string {
	return strings.TrimRight(s, "/")
}
