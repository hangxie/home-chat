package config

import "testing"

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
