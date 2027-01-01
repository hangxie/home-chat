// Package observe provides server-side logging and aggregate Prometheus metrics.
package observe

import (
	"net/http"

	"github.com/hangxie/home-chat/server/internal/config"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// A dedicated registry keeps the public scrape limited to these aggregates.
// Labels are bounded server-defined values, never identifiers from clients.
var (
	registry  = prometheus.NewRegistry()
	factory   = promauto.With(registry)
	buildInfo = factory.NewGauge(prometheus.GaugeOpts{
		Name: "vchat_build_info", Help: "HomeChat server version.",
		ConstLabels: prometheus.Labels{"version": config.Version},
	})
	Connections = factory.NewGauge(prometheus.GaugeOpts{
		Name: "vchat_websocket_connections", Help: "Open WebSocket connections.",
	})
	ActiveTurns = factory.NewGauge(prometheus.GaugeOpts{
		Name: "vchat_active_turns", Help: "Turns currently being processed.",
	})
	Turns = factory.NewCounterVec(prometheus.CounterOpts{
		Name: "vchat_turns_total", Help: "Finished turns by outcome.",
	}, []string{"result"})
	TurnDuration = factory.NewHistogram(prometheus.HistogramOpts{
		Name:    "vchat_turn_duration_seconds",
		Help:    "Server processing time for a turn, excluding upload and client playback.",
		Buckets: []float64{0.1, 0.25, 0.5, 1, 2, 5, 10, 20, 30, 60, 120},
	})
	FirstAudio = factory.NewHistogram(prometheus.HistogramOpts{
		Name: "vchat_first_audio_seconds", Help: "Time from turn processing start to first output audio.",
	})
	AudioBytes = factory.NewCounterVec(prometheus.CounterOpts{
		Name: "vchat_audio_bytes_total", Help: "WebSocket audio payload bytes, excluding frame headers.",
	}, []string{"direction"})
	Requests = factory.NewCounterVec(prometheus.CounterOpts{
		Name: "vchat_peer_requests_total", Help: "Outbound HTTP attempts by HTTP outcome, including retries.",
	}, []string{"peer", "operation", "result"})
	ResponseTime = factory.NewHistogramVec(prometheus.HistogramOpts{
		Name: "vchat_peer_response_seconds", Help: "Time to HTTP response headers or transport failure.",
	}, []string{"peer", "operation"})
)

func Metrics() http.Handler {
	buildInfo.Set(1)
	for _, result := range []string{"completed", "failed", "canceled"} {
		Turns.WithLabelValues(result)
	}
	for _, direction := range []string{"in", "out"} {
		AudioBytes.WithLabelValues(direction)
	}
	return promhttp.HandlerFor(registry, promhttp.HandlerOpts{})
}
