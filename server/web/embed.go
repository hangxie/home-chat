package web

import "embed"

// Assets embeds the standalone voice chat Web UI served at `/` and `/assets/*`.
//
//go:embed index.html app.js mic_levels.js audio_stream.js style.css
var Assets embed.FS
