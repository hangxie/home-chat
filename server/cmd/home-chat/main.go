package main

import (
	"context"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/hangxie/home-chat/server/internal/app"
	"github.com/hangxie/home-chat/server/internal/auth"
	"github.com/hangxie/home-chat/server/internal/backend"
	"github.com/hangxie/home-chat/server/internal/config"
	"github.com/hangxie/home-chat/server/internal/observe"
)

func main() {
	cfg := config.Load()

	logger, err := observe.NewLogger(os.Stderr, cfg.LogLevel)
	if err != nil {
		slog.Error(err.Error())
		os.Exit(1)
	}
	slog.SetDefault(logger)
	slog.Info("HomeChat starting", "version", config.Version)
	authMgr, err := auth.NewManager(cfg, nil)
	if err != nil {
		slog.Error("cannot initialize authentication", "error", err)
		os.Exit(1)
	}
	if !cfg.AuthEnabled() {
		slog.Warn("VCHAT_OIDC_ISSUER is unset; running without Zitadel authentication (local dev mode)")
	} else if cfg.SessionSecretAuto {
		slog.Warn("VCHAT_SESSION_SECRET is unset; generated ephemeral secret (set a shared secret when running 2+ replicas)")
	}
	backendClient := backend.NewClient(cfg)
	defer backendClient.CloseIdleConnections()

	handler := app.New(cfg, authMgr, backendClient)
	srv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           handler,
		ReadHeaderTimeout: 15 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	listener, err := net.Listen("tcp", srv.Addr)
	if err != nil {
		slog.Error("listen failed", "error", err)
		os.Exit(1)
	}
	slog.Info("HomeChat listening", "address", listener.Addr(), "opus", cfg.FFmpegAvailable(), "auth", cfg.AuthEnabled(), "log_level", cfg.LogLevel)
	if err := serve(ctx, srv, listener, handler.ShutdownWebSockets, 10*time.Second); err != nil {
		slog.Error("server failed", "error", err)
		os.Exit(1)
	}
}

func serve(ctx context.Context, srv *http.Server, listener net.Listener, shutdownSockets func(context.Context) error, timeout time.Duration) error {
	stopped := make(chan error, 1)
	go func() { stopped <- srv.Serve(listener) }()
	select {
	case err := <-stopped:
		return err
	case <-ctx.Done():
	}
	drain, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	sockets := make(chan error, 1)
	go func() { sockets <- shutdownSockets(drain) }()
	httpErr := srv.Shutdown(drain)
	err := <-stopped
	if errors.Is(err, http.ErrServerClosed) {
		err = nil
	}
	socketErr := <-sockets
	// A signal requested this stop. Report unfinished work without triggering
	// an on-failure restart solely because the grace period elapsed.
	if drain.Err() == context.DeadlineExceeded && (httpErr == context.DeadlineExceeded || socketErr == context.DeadlineExceeded) {
		slog.Warn("shutdown grace period expired", "timeout", timeout)
		if httpErr == context.DeadlineExceeded {
			httpErr = srv.Close()
		}
		if socketErr == context.DeadlineExceeded {
			socketErr = nil
		}
	}
	return errors.Join(err, httpErr, socketErr)
}
