package config

import (
	"runtime/debug"
	"testing"
)

func TestBuildVersion(t *testing.T) {
	for input, want := range map[string]string{
		"v1.2.3": "1.2.3",
		"v0.0.0-20270101000000-abcdef123456+dirty": "0.0.0-20270101000000-abcdef123456+dirty",
		"(devel)": "devel",
		"":        "devel",
	} {
		info := &debug.BuildInfo{Main: debug.Module{Version: input}}
		if got := buildVersion(info, true); got != want {
			t.Errorf("buildVersion(%q) = %q, want %q", input, got, want)
		}
	}
	if buildVersion(nil, false) != "devel" {
		t.Fatal("missing build info should report devel")
	}
}

func TestServerEnvironment(t *testing.T) {
	t.Setenv("CHAT_LOG_LEVEL", "debug")
	t.Setenv("VCHAT_LOG_LEVEL", "trace")
	t.Setenv("VCHAT_LISTEN_ADDR", ":8090")
	t.Setenv("VCHAT_OIDC_AUDIENCE", "api")
	t.Setenv("VCHAT_TRUST_PROXY_AUTH", "true")
	t.Setenv("VCHAT_MAX_UPLOAD_BYTES", "12345")
	cfg := Load()
	if cfg.LogLevel != "trace" || cfg.ListenAddr != ":8090" || cfg.OIDCAudience != "api" || !cfg.TrustProxyAuth || cfg.MaxUploadBytes != 12345 {
		t.Fatal("server environment was not applied")
	}
	t.Setenv("VCHAT_LOG_LEVEL", "")
	if Load().LogLevel != "debug" {
		t.Fatal("missing CHAT_LOG_LEVEL fallback")
	}
}
