package app

import (
	"context"
	"encoding/json"
	"io"
	"io/fs"
	"net/http"
	"strings"

	"github.com/hangxie/home-chat/server/internal/audio"
	"github.com/hangxie/home-chat/server/internal/auth"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
	"github.com/hangxie/home-chat/server/internal/turn"
	"github.com/hangxie/home-chat/server/internal/ws"
	"github.com/hangxie/home-chat/server/web"
)

const websocketPattern = "GET /api/ws"

// Server wires HTTP routes, Zitadel auth middleware, embedded Web UI, and WS /api/ws.
type Server struct {
	cfg          config.Config
	auth         *auth.Manager
	backend      turn.Backend
	orchestrator *turn.Orchestrator
	wsHandler    *ws.Handler
	mux          *http.ServeMux
}

// New constructs a Server ready to serve HTTP and WebSocket traffic.
func New(cfg config.Config, authMgr *auth.Manager, b turn.Backend) *Server {
	orch := turn.NewOrchestrator(cfg, b)
	s := &Server{
		cfg:          cfg,
		auth:         authMgr,
		backend:      b,
		orchestrator: orch,
		wsHandler:    ws.NewHandler(cfg, orch),
		mux:          http.NewServeMux(),
	}
	s.registerRoutes()
	return s
}

func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Pattern is populated by ServeMux only after dispatch. Match upgrades
	// before tracing so the connection does not inherit a per-request trace.
	_, pattern := s.mux.Handler(r)
	observe.Serve(s.mux, w, r, pattern == websocketPattern)
}

func (s *Server) registerRoutes() {
	// Public operational & OIDC bootstrap routes.
	s.mux.HandleFunc("GET /health", s.handleHealth)
	s.mux.Handle("GET /metrics", observe.Metrics())
	s.mux.HandleFunc("GET /api/config", s.handleConfig)

	// Zitadel browser OIDC login/callback/logout routes.
	s.mux.HandleFunc("GET /auth/login", s.auth.HandleLogin)
	s.mux.HandleFunc("GET /auth/callback", s.auth.HandleCallback)
	s.mux.HandleFunc("GET /auth/logout", s.auth.HandleLogout)
	s.mux.HandleFunc("POST /auth/logout", s.auth.HandleLogout)

	// Authenticated API & WebSocket routes (always return JSON 401, never 302).
	s.mux.Handle("GET /api/me", s.auth.RequireAPI(http.HandlerFunc(s.handleMe)))
	s.mux.Handle("GET /api/voices", s.auth.RequireAPI(http.HandlerFunc(s.handleVoices)))
	s.mux.Handle("GET /api/models", s.auth.RequireAPI(http.HandlerFunc(s.handleModels)))
	s.mux.Handle("POST /api/transcribe", s.auth.RequireAPI(http.HandlerFunc(s.handleTranscribe)))
	s.mux.Handle("POST /api/compact", s.auth.RequireAPI(http.HandlerFunc(s.handleCompact)))
	s.mux.Handle(websocketPattern, s.auth.RequireAPI(s.wsHandler))

	// Embedded Web UI (protected by browser Zitadel login when OIDC is enabled).
	webFS, _ := fs.Sub(web.Assets, ".")
	fileServer := http.FileServer(http.FS(webFS))
	s.mux.Handle("GET /assets/", s.auth.RequireWeb(http.StripPrefix("/assets/", fileServer)))
	s.mux.Handle("GET /{$}", s.auth.RequireWeb(http.HandlerFunc(s.handleIndex)))
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":  "ok",
		"version": config.Version,
	})
}

func (s *Server) handleConfig(w http.ResponseWriter, _ *http.Request) {
	scopes := []string{"openid", "profile", "email", "offline_access"}
	if s.cfg.OIDCAudience != "" {
		scopes = append(scopes, "urn:zitadel:iam:org:project:id:"+s.cfg.OIDCAudience+":aud")
	}
	payload := map[string]any{
		"version":          config.Version,
		"max_upload_bytes": s.cfg.MaxUploadBytes,
		"oidc": map[string]any{
			"enabled":          s.cfg.AuthEnabled(),
			"issuer":           s.cfg.OIDCIssuer,
			"mobile_client_id": s.cfg.OIDCMobileClientID,
			"redirect_uri":     s.cfg.OIDCMobileRedirectURI,
			"scopes":           scopes,
		},
		"defaults": map[string]any{
			"voice":          s.cfg.Voice,
			"model":          s.cfg.LLMModel,
			"system_prompt":  s.cfg.SystemPrompt,
			"max_tokens":     s.cfg.LLMMaxTokens,
			"context_tokens": s.cfg.ContextTokens,
		},
		"features": map[string]any{
			"opus": s.cfg.FFmpegAvailable(),
			"mcp":  false,
		},
	}
	writeJSON(w, http.StatusOK, payload)
}

func (s *Server) handleMe(w http.ResponseWriter, r *http.Request) {
	user, _ := auth.UserFromContext(r.Context())
	if user == nil {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"sub":          user.Sub,
		"name":         user.Name,
		"email":        user.Email,
		"auth_enabled": s.cfg.AuthEnabled(),
	})
}

func (s *Server) handleVoices(w http.ResponseWriter, r *http.Request) {
	voices, err := s.backend.ListVoices(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "TTS unavailable: " + err.Error()})
		return
	}
	def := s.cfg.Voice
	if !contains(voices, def) {
		if def != "" {
			observe.Logger(r.Context()).Warn("configured default missing from backend list", "resource", "voices")
		}
		if len(voices) > 0 {
			def = voices[0]
		} else {
			def = ""
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"voices":  voices,
		"default": def,
	})
}

func (s *Server) handleModels(w http.ResponseWriter, r *http.Request) {
	models, err := s.backend.ListModels(r.Context())
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "LLM unavailable: " + err.Error()})
		return
	}
	def := s.cfg.LLMModel
	if !contains(models, def) {
		if def != "" {
			observe.Logger(r.Context()).Warn("configured default missing from backend list", "resource", "models")
		}
		if len(models) > 0 {
			def = models[0]
		} else {
			def = ""
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"models":  models,
		"default": def,
	})
}

func (s *Server) handleTranscribe(w http.ResponseWriter, r *http.Request) {
	maxBytes := s.cfg.MaxUploadBytes
	if maxBytes <= 0 {
		maxBytes = 32 * 1024 * 1024
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)

	var audioBytes []byte

	if strings.HasPrefix(r.Header.Get("Content-Type"), "multipart/form-data") {
		if err := r.ParseMultipartForm(maxBytes); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid multipart upload: " + err.Error()})
			return
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing file field"})
			return
		}
		defer file.Close()
		audioBytes, err = io.ReadAll(io.LimitReader(file, maxBytes))
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "failed reading uploaded file"})
			return
		}
	} else {
		var err error
		audioBytes, err = io.ReadAll(io.LimitReader(r.Body, maxBytes))
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "failed reading audio body"})
			return
		}
	}
	f, dErr := audio.DetectFormat(audioBytes)
	if dErr != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": dErr.Error()})
		return
	}
	res, err := s.backend.Transcribe(r.Context(), audioBytes, f.Extension, f.ContentType)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "STT failed: " + err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleCompact(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 10*1024*1024)
	var req turn.CompactRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}
	res, err := s.orchestrator.Compact(r.Context(), req)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleIndex(w http.ResponseWriter, _ *http.Request) {
	data, err := web.Assets.ReadFile("index.html")
	if err != nil {
		http.Error(w, "web UI missing", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func contains(list []string, target string) bool {
	if target == "" {
		return false
	}
	for _, item := range list {
		if item == target {
			return true
		}
	}
	return false
}

// ShutdownWebSockets cancels hijacked connections independently of HTTP draining.
func (s *Server) ShutdownWebSockets(ctx context.Context) error { return s.wsHandler.Shutdown(ctx) }
