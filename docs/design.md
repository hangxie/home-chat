# HomeChat Design Document

**Implementation status.** The Go server and embedded web client implement the shared protocol. The Flutter app still connects directly to STT, LLM, and TTS as described in the [mobile setup guide](../README.md#flutter-mobile-app). The mobile WebSocket, OIDC, and Opus sections specify the follow-up migration.

The target architecture has two components.

- **`server/`** — A standalone Go voice-chat server (`home-chat`) with an embedded web UI (`embed.FS`),
  replacing [`hangxie/ray-images/serve/chat`](https://github.com/hangxie/ray-images/tree/main/serve/chat).
- **Flutter mobile app (Android + iOS)** — A native voice-chat client talking to `server/` over
  WebSocket with Zitadel OIDC authentication.

Instead of exposing three separate backend endpoints and tokens to every client, `server/` sits in
front of the OpenAI-compatible **STT**, **LLM**, and **TTS** services, handles turn orchestration
and streaming Opus transcoding, and serves both the web and mobile clients over one WebSocket
protocol.

### Scope & Design Principles
- **Voice chat only**: `server/` does **not** expose `/tts/`, `/stt/`, or `/llm/` proxy endpoints or
  debug consoles. Dedicated troubleshooting UIs belong on the STT/TTS services themselves.
- **No direct-to-3-backends mode on mobile**: Once migrated to `server/`, the mobile app configures
  only a single server URL and authenticates with Zitadel.
- **Client-owned sessions (for now)**: Conversation `history`, `summary`, and `system_prompt` live
  on the client and are sent per turn/compaction. Replicas stay stateless and horizontally scalable.
- **WebSocket from Day 1**: Single persistent bidirectional connection carrying JSON control/events
  and binary audio frames (zero base64 overhead, instant barge-in cancellation).
- **MCP-ready**: Tool calling is deferred to a later phase, but the server-side LLM loop and
  WebSocket event schema are designed so MCP support plugs in without breaking clients.

---

## 1. Architecture Overview

```mermaid
flowchart TD
  Mobile["Flutter Mobile App<br/>Zitadel PKCE · Local VAD · Native Audio"]
  Web["Embedded Web UI<br/>Zitadel Login · Browser VAD · WebCodecs"]
  LB["Ingress / Load Balancer<br/>vchat.homelab.xiehang.com"]
  Srv["HomeChat Server (2+ stateless replicas)<br/>Auth · WS Hub · Turn Orchestrator · Opus Encoder"]
  STT["STT Service<br/>POST /audio/transcriptions"]
  LLM["LLM Service<br/>POST /chat/completions"]
  TTS["TTS Service<br/>POST /audio/speech (SSE PCM)"]
  MCP["Future: MCP Servers<br/>External / Homelab Tools"]

  Mobile -->|"HTTPS + WS /api/ws (Bearer JWT)"| LB
  Web -->|"HTTPS + WS /api/ws (Session Cookie)"| LB
  LB --> Srv
  Srv -->|"16 kHz WAV / WebM"| STT
  Srv -->|"JSON + SSE tokens"| LLM
  Srv -.->|"Future tool calls"| MCP
  Srv -->|"Sentence chunks -> SSE 24 kHz PCM"| TTS
```

### Why a standalone Go server in a monorepo
- **Standalone Go service**: `home-chat` is pure I/O orchestration (many idle WebSockets, HTTP
  streaming, instant `context.CancelFunc` teardown, future concurrent MCP tool fan-out). Go gives
  tiny memory footprint (~20 MB), clean concurrency without Ray Serve's `max_ongoing_requests`
  slot limits, and decouples UI/chat/MCP releases from heavy GPU `ray-images` builds.
- **Monorepo (`home-chat`)**: Keeping `server/` (Go + embedded web UI) alongside the Flutter app
  lets the WebSocket protocol, server, web UI, and mobile client evolve in lockstep.

### Repository Layout
- `server/` — HomeChat Go service:
  - `cmd/home-chat/` — Entrypoint and graceful shutdown.
  - `internal/config/` — Environment configuration (`VCHAT_*`).
  - `internal/app/` — HTTP router, REST endpoints, and static Web UI handler.
  - `internal/auth/` — Zitadel JWT access token verifier (mobile) and stateless AES-GCM
    encrypted OIDC session cookies (web).
  - `internal/ws/` — WebSocket hub, binary framing, `turn_id` routing, heartbeat ping/pong.
  - `internal/turn/` — Turn orchestrator: STT → LLM (future MCP tool loop) → `Chunker` → TTS →
    streaming Ogg Opus encoder, with per-turn `context.WithCancel`.
  - `internal/backend/` — Shared `http.Transport` keep-alive clients for STT, LLM, and TTS.
  - `internal/audio/` — Audio container detection, streaming speech tempo adjustment and Ogg Opus encoding in Go with `CGO_ENABLED=0`.
  - `web/` — Embedded static web UI (`index.html`, `app.js`, `audio_stream.js`, `mic_levels.js`, `style.css`) served
    via `embed.FS`.
- `lib/` — Flutter mobile client:
  - `lib/core/` — Pure-Dart VAD, WAV encoder, `OggOpusParser`, conversation models, constants.
  - `lib/services/` — `OidcAuthService` (Zitadel PKCE), `HomeChatClient` (`WS /api/ws` + REST), and
    `SettingsStore`.
  - `lib/audio/` — Mic capture (`record`), OS audio session (`audio_session`), native audio playback
    bridge (`VoicePcmPlayer.kt` / `AppDelegate.swift` with native Opus decoding).
  - `lib/state/` — `ChatController` orchestrating turns, barge-in, hands-free VAD, and background
    compaction.
  - `lib/ui/` & `lib/l10n/` — Material 3 `ChatScreen`, Basic/Advanced `SettingsScreen`, and `en`/`zh`
    localization.

### Multi-Replica / High-Availability Design
Nothing prevents running **2+ replicas** of `server/` behind a load balancer:
- **Sticky WebSockets + client-owned state**: All frames of an active connection stay on one
  replica; if a client disconnects and reconnects to another replica, client-held `history` and
  `summary` resume the conversation seamlessly.
- **Stateless mobile auth**: Every replica caches Zitadel's JWKS keys and validates Bearer JWTs
  locally. Opaque tokens are rejected.
- **Stateless web auth (no Redis/DB needed)**: Both the short-lived OIDC `state`/PKCE verifier and
  the logged-in web session are stored in **AES-GCM encrypted cookies** keyed by a shared
  `VCHAT_SESSION_SECRET` env var across replicas. The cookie holds only compact claims (`sub`,
  `name`, `email`, `exp` — ~300 bytes, well below the 4 KB browser limit), not raw Zitadel tokens.

---

## 2. Authentication (Zitadel OIDC)

Set `VCHAT_OIDC_ISSUER` to enable authentication. Without an issuer the server runs in unauthenticated local development mode. Trusted proxy authentication requires an issuer. When using `VCHAT_TRUST_PROXY_AUTH`, restrict direct access to the proxy and strip incoming client identity headers there.

Browser login requires `VCHAT_OIDC_WEB_CLIENT_ID`. For bearer access set `VCHAT_OIDC_AUDIENCE` to the Zitadel **project ID containing the backend API** and configure JWT access tokens. This value must differ from the web and mobile client IDs. The server adds the [project audience scope](https://zitadel.com/docs/apis/openidoauth/scopes) to `oidc.scopes` when configured. Mobile clients request all returned scopes. An audience identifies the intended API. Enforce any user or project membership restrictions separately as described in [Zitadel’s authorization guidance](https://help.zitadel.com/security-best-practices-validating-audience-aud-claims-in-zitadel-access-tokens). A configured mobile client ID requires this audience. Browser-only deployments can leave both mobile client ID and API audience unset.

### Public bootstrap (`GET /api/config`)
`GET /api/config` is intentionally unauthenticated and returns only non-secret public metadata:
```json
{
  "version": "0.2.0",
  "max_upload_bytes": 33554432,
  "oidc": {
    "enabled": true,
    "issuer": "https://auth.homelab.xiehang.com",
    "mobile_client_id": "<zitadel-native-app-client-id>",
    "redirect_uri": "com.xiehang.homechat://auth/callback",
    "scopes": ["openid", "profile", "email", "offline_access", "urn:zitadel:iam:org:project:id:<backend-project-id>:aud"]
  },
  "defaults": {
    "voice": "anna",
    "model": "qwen3.5-9b",
    "system_prompt": "...",
    "max_tokens": 512,
    "context_tokens": 16384
  },
  "features": {
    "opus": true,
    "mcp": false
  }
}
```
With this endpoint, mobile users only enter **one Server URL** and tap **Sign in with Zitadel** — no
manual issuer URL, client ID, or backend API tokens.

### Mobile client (OIDC Authorization Code + PKCE)
- Configured as a Zitadel **Native App** (PKCE, no client secret) with `offline_access` enabled.
- Flutter launches the system browser / ASWebAuthenticationSession / Custom Tabs via PKCE, receives
  the redirect on `com.xiehang.homechat://auth/callback`, exchanges the code at Zitadel's token
  endpoint, and stores tokens in `FlutterSecureStorage` (Android encrypted storage / iOS Keychain).
- Sends `Authorization: Bearer <access_token>` on REST calls and on the `WS /api/ws` HTTP upgrade
  request. Silently refreshes expired access tokens using the refresh token before reconnecting.
- The server verifies the signature, issuer, expiration and API audience. The `aud` claim must contain the configured audience. The authorized party (`azp`) cannot substitute for it. Signing keys are cached for 15 minutes with at most one refresh attempt per 30 seconds on misses. A shared refresh has a 10-second timeout independent of the initiating client. Expired keys stay invalid if discovery fails.

### Web client (Zitadel Browser Login)

The web app can leave **User Info inside ID Token** disabled. After verifying the ID token and nonce, the server can fill missing name and email fields from [UserInfo](https://zitadel.com/docs/apis/openidoauth/endpoints) using the access token returned by the same code exchange. The profile must match the verified subject. Profile lookup failure leaves the original identity unchanged.

- Supports two deployment modes cleanly:
  1. **Direct OIDC in `server/`** (recommended): `/auth/login` → Zitadel PKCE redirect →
     `/auth/callback` verifies the ID token audience and login nonce and sets an `HttpOnly; Secure; SameSite=Lax` AES-GCM encrypted session cookie;
     `/auth/logout` clears it. Browser `new WebSocket("/api/ws")` sends the cookie automatically on
     upgrade.
  2. **Upstream auth proxy** (if fronted by `oauth2-proxy` / forward-auth): Ingress passes
     authenticated browser requests through and forwards `Authorization: Bearer <jwt>` for mobile
     without issuing 302 login redirects on `/api/*`.
- **No HTML redirect traps**: Unauthenticated requests to `/api/*` always return `401 Unauthorized`
  with JSON (`{"error": "unauthorized"}`), never a `302` redirect to an HTML login page.

---

## 3. Server HTTP & WebSocket API

### 3.1 REST Endpoints

| Endpoint | Auth | Purpose |
| --- | --- | --- |
| `GET /` | Web auth | Embedded Web UI (`index.html` + JS/CSS) |
| `GET /health` | Public | Process liveness and version, independent of backend availability |
| `GET /metrics` | Public | Prometheus counters, gauges and histograms for this server process |
| `GET /api/config` | Public | Zitadel OIDC metadata, server defaults, feature flags |
| `GET /api/me` | Required | Current user and authentication status |
| `GET /auth/login`, `GET /auth/callback` | Public | Start and complete browser login |
| `GET /auth/logout`, `POST /auth/logout` | Public | Clear the session and redirect to sign out |
| `GET /api/voices` | Required | List registered TTS voices (`{"voices": [...], "default": "..."}`) |
| `GET /api/models` | Required | Auto-discover served LLM models (`{"models": [...], "default": "..."}`) |
| `POST /api/transcribe` | Required | One-shot STT transcription for voice-reference clips in Advanced Settings |
| `POST /api/compact` | Required | HTTP equivalent of WS `compact` (optional convenience) |
| `WS /api/ws` | Required | Primary bidirectional turn, audio, cancel, and compaction channel |

### Monitoring

`GET /health` returns `status` and `version` without calling any peers. Go derives the version from the server module’s build information. Tagged releases use `server/vX.Y.Z`, development builds can include a commit and `+dirty`, and builds without version metadata report `devel`. The server logs this version at startup and exposes it in the `version` label of `vchat_build_info`. The web header reads it from `/api/config` and shortens development versions to the commit ID with `*` for local changes. Each replica exposes its own metrics. Scrape each replica separately. Request IDs, turn IDs, identity data and conversation contents are excluded from metric labels.

| Metric | Meaning |
| --- | --- |
| `vchat_build_info` | Gauge with value 1 and the server version in the `version` label |
| `vchat_websocket_connections`, `vchat_active_turns` | Open sockets and turns currently being processed |
| `vchat_turns_total` | Processed turns by `result` (`completed`, `canceled`, `failed`) |
| `vchat_turn_duration_seconds`, `vchat_first_audio_seconds` | Server processing time and time to first outbound audio frame, excluding client recording, upload and playback |
| `vchat_audio_bytes_total` | WebSocket audio payload bytes by `direction` (`in`, `out`) |
| `vchat_peer_requests_total` | HTTP attempts by `peer`, `operation` and `result`, including retries |
| `vchat_peer_response_seconds` | Time to HTTP headers or transport failure by peer and operation |

An HTTP success can still be followed by a streaming failure. Check the turn outcome and [server logs](../README.md#logs-and-monitoring) for the failing stage.

### 3.2 WebSocket Protocol (`WS /api/ws`)

The WebSocket carries **Text frames (UTF-8 JSON)** for control/events and **Binary frames** for
audio. Mixing text and binary eliminates the 33% base64 overhead and works natively in both browser
`WebSocket` (`binaryType = "arraybuffer"`) and Dart `dart:io` `WebSocket`.

For each valid `turn.start` and `compact` request, the server generates a new `trace_id` and includes it in the corresponding JSON events. Backend calls carry the same value in `X-Request-ID`. Binary frames retain the existing `turn_id` header. REST responses expose their own trace in `X-Request-ID`.

#### Connection lifecycle & resilience
- **Heartbeat**: Server sends WebSocket `Ping` frames every `25 s` (closing after missed `Pong`) so
  reverse proxies (Nginx/Traefik/Cloudflare) and mobile carrier NATs do not silently drop idle
  sockets.
- **Reconnect** — The web client checks `/api/me` before reconnecting with exponential backoff. On a 401 it pauses for sign-in in another tab. Resume in the original tab with the same account to keep the conversation. Closing or reloading that tab clears its in-memory history and summary.
- **Interrupted turns** — Keep user input already received and mark partial replies as interrupted. A terminal error discards the failed exchange. If the socket closes before any reply text arrives, the browser excludes that turn from history and prompts the user to repeat or resend the message. Audio already received for a completed turn can finish playing after disconnect.
- **Shutdown** — Active replies share the HTTP server’s 10-second drain window. Idle sockets close immediately. Remaining work is canceled at the deadline. A signal-triggered drain timeout logs a warning and exits successfully unless another server error occurred.
- **`turn_id` isolation**: Clients assign a monotonic `uint32` `turn_id` (`1, 2, 3, ...`) to every
  turn. Every server JSON event and every binary frame carries `turn_id`. On barge-in, the client
  advances `activeTurnId` and immediately drops any in-flight events or audio frames from older
  turns.

#### Binary Frame Formats (big-endian)

**Uplink (Client → Server)** — voice utterance audio:
```text
+-------------------+--------------------------------+
| turn_id (4 bytes) | raw audio payload (N bytes)    |
+-------------------+--------------------------------+
```

**Downlink (Server → Client)** — streamed TTS audio:
```text
+-------------------+-----------------------+------------------+-----------------+--------------------------+
| turn_id (4 bytes) | chunk_index (2 bytes) | codec (1 byte)   | flags (1 byte)  | audio payload (N bytes)  |
+-------------------+-----------------------+------------------+-----------------+--------------------------+
```
- `codec`: `0 = pcm` (16-bit LE mono PCM at the rate in `audio_meta`), `1 = opus` (whole Ogg Opus pages).
- `flags`: bit `0` (`0x01`) = `chunk_end` (final frame of sentence `chunk_index`).

#### Client → Server JSON Messages

1. **`turn.start`** — Starts a voice or text turn (implicitly cancels any active turn on this socket):
   ```json
   {
     "type": "turn.start",
     "turn_id": 4,
     "text": "",
     "expect_audio": true,
     "audio_format": "wav",
     "codec": "opus",
     "history": [
       {"role": "user", "content": "..."},
       {"role": "assistant", "content": "..."}
     ],
     "summary": "",
     "system_prompt": "",
     "model": "",
     "max_tokens": 0,
     "context_tokens": 0,
     "voice": "anna",
     "tts": {
       "task_type": "Base",
       "ref_audio": "",
       "reuse_ref_audio": false,
       "ref_text": "",
       "x_vector_only_mode": false,
       "speed": 1.0,
       "instructions": "",
       "seed": null
     }
   }
   ```
   - Empty/omitted optional fields (`system_prompt`, `model`, `max_tokens`, `context_tokens`, `voice`, `tts.*`) fall
     back to server defaults so Basic-mode clients send a minimal payload while Advanced Settings
     have full control.
   - For typed text turns, set `"text": "..."` and `"expect_audio": false` (no binary frames).
   - For voice turns, send 1..N uplink binary frames followed by `turn.audio_end`. Today clients send
     the completed utterance in one frame and immediately follow with `turn.audio_end`; keeping the
     framed sequence allows streaming STT to be added later without changing the protocol.

2. **`turn.audio_end`** — Signals end of uploaded audio for `turn_id`:
   ```json
   {"type": "turn.audio_end", "turn_id": 4}
   ```

3. **`turn.cancel`** — Immediate barge-in / Stop without closing the WebSocket:
   ```json
   {"type": "turn.cancel", "turn_id": 4}
   ```
   Server cancels the turn's `context.Context`, immediately aborting in-flight STT/LLM/TTS backend
   HTTP requests (and any future MCP tool calls).

4. **`compact`** — Background conversation compaction (runs concurrently without blocking turns):
   ```json
   {
     "type": "compact",
     "req_id": "c-1",
     "history": [...],
     "summary": "...",
     "system_prompt": "...",
     "model": ""
   }
   ```

   Only one compaction may run per connection. Concurrent requests receive `compact.error` with their own `req_id`.

5. **`ping`** — Optional application-level keepalive. The server replies with `{"type":"pong"}`.

#### Server → Client JSON Events

| Event `type` | Payload fields | Notes |
| --- | --- | --- |
| `transcript` | `turn_id`, `text`, `language`, `seconds`, `format` | Sent after STT finishes (voice turns) |
| `user` | `turn_id`, `content` | Exact user message sent to LLM (with language suffix) for client history cache parity |
| `tool_call` | `turn_id`, `call_id`, `name`, `status` (`running`\|`done`\|`error`), `summary?` | Reserved for future MCP tool calls |
| `text` | `turn_id`, `delta` | Streamed LLM text delta |
| `audio_meta` | `turn_id`, `index`, `text`, `codec`, `sample_rate` | Sent once before binary frames for TTS sentence `index` |
| `done` | `turn_id`, `reply`, `timings`, `usage`, `compact` | End of turn; `compact: true` signals client to trigger background `compact` |
| `error` | `turn_id`, `stage` (`stt`\|`llm`\|`tts`\|`tool`\|`protocol`), `message` | Terminal except for `tts`, which allows the text reply to continue. Discard failed turns from history and do not wait for `done` after terminal errors. |
| `pong` | None | Response to JSON `ping` |
| `compact.done` | `req_id`, `summary`, `keep` | Compaction result (`keep` = trailing messages to retain verbatim) |
| `compact.error` | `req_id`, `message` | Compaction failure |

---

## 4. Backend Pipeline & Audio Format Choices

`server/` talks to three internal OpenAI-compatible backends using a shared Go `http.Transport`
keep-alive pool (`MaxIdleConnsPerHost`, TLS reuse) and per-turn `context.Context` cancellation.
Backend URLs and Bearer tokens (`VCHAT_{STT,LLM,TTS}_URL`, `VCHAT_{STT,LLM,TTS}_TOKEN`) exist only
in server configuration.

LLM and TTS streams share an SSE reader. It accepts LF, CRLF and CR line endings, strips one initial UTF-8 byte order mark and joins multiline data fields. Each line and each assembled event payload is limited to 4 MiB. A blank line completes an event. The reader discards any unfinished event at EOF.

### 4.1 Speech-to-Text (STT)
- Calls `POST {stt_url}/audio/transcriptions` (`multipart/form-data`, `response_format=verbose_json`).
- **Uplink audio format**:
  - **Mobile**: 16 kHz, 16-bit LE mono WAV (`speech.wav`, ~32 kB/s, ~160 kB for a 5 s utterance).
    Hands-free VAD, live audio meter, and the 0.3 s circular preroll buffer already consume raw
    16 kHz PCM from `record`; prepending a 44-byte WAV header is zero-cost and avoids mobile
    encoder/muxer quirks.
  - **Web**: Browser `MediaRecorder` (`audio/webm;codecs=opus`, `audio/ogg;codecs=opus`, or
    `audio/mp4`).
  - `server/` inspects container magic bytes to set the filename/MIME forwarded to Whisper/vLLM-Omni.

### 4.2 Large Language Model (LLM)
- Each nonempty SSE event must contain one JSON object or the final `[DONE]` marker. The server reports an error for malformed events or a stream that ends without a blank line after `[DONE]`.
- Calls `POST {llm_url}/chat/completions` (`stream: true` for turns, `stream: false` for compaction)
  and `GET {llm_url}/models` for model discovery. The fallback model is cached for one minute. After a discovery error, the server uses the last known model for 10 seconds before retrying. With no cached model, the next turn retries immediately.
- **`chat_template_kwargs.enable_thinking: false`**: Suppresses reasoning tokens on hybrid thinking
  models (e.g. Qwen3/3.5) that would cause a multi-second silent pause before the first spoken word.
- **`stream_options.include_usage: true`**: Returns `prompt_tokens`, `completion_tokens`, and
  `prompt_tokens_details.cached_tokens` for latency captions and compaction threshold checks.
- **Prefix-cache-friendly prompt layout**:
  - `system` message (`system_prompt + language_rule + optional summary`) stays byte-for-byte
    identical across turns so KV/prefix caches remain warm.
  - Reply language is inferred from unambiguous script first (Kana → `japanese`, Hangul → `korean`,
    Han → `chinese`), falling back to Whisper's detected language, and appended to the latest user
    message as `(Reply in <Language>.)`.
- **Retry & stream validation**: Retries once after `1 s` on connection error or HTTP `>= 500`
  before any token has arrived (never retries 4xx, cancelled turns, or mid-stream errors). Detects
  in-stream `error` frames after HTTP 200 and fails if EOF arrives before `data: [DONE]`.
- **Background compaction**: Triggered when `prompt_tokens + completion_tokens` (or `utf8Bytes / 3`
  fallback) reaches `context_tokens` (default `16384`). Appends the summary prompt to the exact
  conversation prefix to reuse KV cache, keeps the last `4` messages aligned forward to a `user`
  message boundary, and folds older turns into `summary`. Guarded on the client by a
  `conversationId` counter so results from before a **New conversation** tap are discarded.

### 4.3 Text-to-Speech (TTS) & Opus Transcoding
- Calls `GET {tts_url}/audio/voices` and `POST {tts_url}/audio/speech` with
  `response_format: "pcm"`, retrying HTTP `429`/`503` every `300 ms` up to
  `20 s` (aborted immediately on `ctx.Done()`).
- **Speed (0.25×–2×)**
  - **Validation.** Omitting speed or sending zero selects 1×. The server rejects nonzero values outside 0.25×–2× at turn start and treats 0.999 through 1.001 as 1×.
  - **Streaming.** HomeChat always requests normal-speed PCM over SSE. At 1×, PCM passes through unchanged. At other speeds, the server adjusts tempo before sending PCM or encoding Opus.
  - **Pitch preservation.** Waveform similarity overlap-add (WSOLA) aligns overlapping speech windows near the requested input position and crossfades them in 20 ms steps. Each sentence has its own buffer. Completion uses shorter crossfades to follow the remaining speech through the end of the sentence. Cancellation discards the tail.
- **Sample rate**: The server accepts 8–192 kHz mono input for PCM playback and 8–48 kHz for Opus to avoid downsampling without an anti-aliasing filter. It uses `X-Audio-Sample-Rate`, then the `rate` media type parameter, then 24 kHz. An SSE delta’s `sample_rate` takes precedence before playback starts. Once audio starts, the rate must stay constant within the sentence chunk.
- **Audio metadata**: Both paths require mono PCM. The server rejects non-mono channel counts in `X-Audio-Channels`, the `channels` media type parameter, or audio deltas. It reads SSE `sample_rate` and `channels` as JSON integers only on `speech.audio.delta` events.
- **Sentence chunking (`TextChunker`)**: Splits streamed LLM text on CJK/newline hard stops
  (`。！？；…\n`), ASCII sentence stops (`.!?;`) followed by whitespace (preserving decimals like
  `3.14`), and pause punctuation (`，,、：:`) after `12` chars on the first chunk (fast
  time-to-first-audio) and `150` chars thereafter. Strips Markdown links, URLs, headings/bullets,
  formatting symbols, and emoji before synthesis.
- **Voice modes** (mutually exclusive per turn):
  - **Server Voice** (default): `"voice": "<selected>"`.
  - **Voice Reference (zero-shot cloning)**: omits `voice`, sends `"ref_audio"`, optional
    `"ref_text"`, and optional `"x_vector_only_mode": true`. Supply a base64 data URI with a recognized audio container and at most 8 MiB of decoded audio. The server detects the container from the bytes and normalizes the MIME type and base64 encoding. Remote URLs and file paths are rejected. To reuse the previous clip on the same WebSocket, omit `ref_audio` and set `reuse_ref_audio` to true. A turn without either field clears the cached clip. Resend the clip after reconnecting. Each WebSocket message must fit within `max_upload_bytes`, including encoding and headers.
  - Optional overrides (`instructions`, `seed`, `task_type`) are forwarded only when
    explicitly configured.
- **Server-side PCM → Opus transcoding**:
  - vLLM-Omni only streams `pcm` and `wav` (`vllm-omni#2461` closed streamed Opus as not planned).
  - [gopus](https://github.com/thesyncim/gopus) encodes 20 ms mono frames in VoIP mode at a target of 32 kbps. It accepts 8, 12, 16, 24 and 48 kHz natively. The server converts other input rates to 48 kHz before encoding.
  - Each packet occupies a complete Ogg page. The first WebSocket audio frame contains both header pages and the first encoded packet. The encoder delay is recorded in OpusHead and the last page’s granule position excludes padding. The web player uses both values to stop playback at the final speech sample.
  - **Client playback**:
    - **Web**: Uses WebCodecs `AudioDecoder` + Ogg page parser (`audio_stream.js`), falling back to
      `codec: "pcm"` when `AudioDecoder` lacks Opus support.
    - **Mobile**: Decodes Ogg Opus packets via OS-native decoders (Android `MediaCodec` `audio/opus`
      / iOS `AudioConverter` `kAudioFormatOpus`) and feeds PCM directly into `VoicePcmPlayer`, with
      `codec: "pcm"` available as a setting/fallback.

---

## 5. Settings UX (Web & Mobile Parity)

Both the Flutter `SettingsScreen` and the embedded Web UI follow the same two-tier layout so
day-to-day setup is simple while power users retain full control:

### Basic Settings (shown by default)
- **Connection / Account**:
  - Mobile: Server URL (`https://vchat.homelab.xiehang.com`) + **Sign in with Zitadel** / account
    status + Sign out.
  - Web: Signed-in user display + Sign out.
- **Voice**: Server voice dropdown (populated from `GET /api/voices`).
- **Hands-free pause timeout**: `0.5 s` – `4.0 s` (default `0.8 s`).
- **Audio codec**: `Auto` (Opus if supported, else PCM) / `Opus` / `PCM`.
- **UI language**: System default / English / 中文.

### Advanced Settings (collapsible section)
- **LLM model**: Model dropdown from `GET /api/models` (or server default).
- **System prompt**: Custom override (blank uses server default).
- **Voice Reference (zero-shot cloning)**: Record a clip or pick an audio file; optional
  `ref_text` with one-tap `POST /api/transcribe`; `x_vector_only_mode` toggle.
- **TTS overrides**: `task_type`, `speed`, `instructions`, `seed`.
- **Context & generation**: `max_tokens`, `context_tokens` compaction threshold, current compaction
  summary preview.
- **Audio / VAD**: Opt-in **Full-duplex voice barge-in** toggle (mobile).

---

## 6. Future Extensibility: MCP Tool Calling

MCP tool calling is intentionally deferred from v1, and nothing in this design blocks adding it:
- **Server-owned LLM loop**: `internal/turn/` already owns the `chat/completions` loop, making it
  straightforward to integrate the official Go MCP SDK (`github.com/modelcontextprotocol/go-sdk`),
  inject OpenAI `tools` schemas, execute tool calls concurrently on the server/LAN, and loop back to
  the LLM before speaking the final answer.
- **Configuration**: MCP servers and secrets live in deployment config (e.g., `VCHAT_MCP_CONFIG`
  pointing to a standard `mcpServers` JSON file), keeping personal credentials out of the repo and
  mobile devices.
- **Protocol & UI hook**: The `tool_call` WebSocket event (`call_id`, `name`, `status`, `summary`)
  is reserved in the protocol so both web and mobile can render live status chips (e.g.
  *"Checking Home Assistant…"*) while tools run.
- **Multi-replica note**: Stateless Streamable HTTP MCP servers scale identically across 2+ replicas
  (only stateful local `stdio` MCP tools need special care if a client reconnects to a different
  replica).

---

## 7. Client Audio Pipeline, VAD & Turn-Taking

### Hands-free VAD (`lib/core/vad_detector.dart` & Web UI)
Hands-free mode requests browser echo cancellation and noise suppression. A 150 Hz high-pass filter reduces wind rumble before detection and recording. Every 10 ms the worklet checks the latest 20 ms of audio for repetition at speech pitches of 75–400 Hz. A 60 ms allowance around voiced sounds accommodates unvoiced consonants. Sustained nonperiodic noise alone does not keep a recording open. Periodic background sounds can still trigger the detector.

While waiting for a reply, speech must exceed `max(0.01, floor × 3)` for 150 ms out of 250 ms. During playback the first strong frame must clear `max(0.01, floor × 6)`. Further syllables can clear the normal threshold. The browser requires 350 ms of speech within 480 ms and resets after a 100 ms gap.

When speech triggers, the browser stops queued playback, cancels the active turn, and records from a microphone stream delayed by 480 ms to retain the opening syllable. Speech above `max(0.006, floor × 2)` keeps the recording open. The silence timeout defaults to 0.8 s. Hold-to-talk uses the live microphone without delay.

- The mobile client uses adaptive energy VAD on 16 kHz mono 16-bit PCM.
  - Adaptive noise floor (`floorDownSeconds = 0.3`, `floorUpSeconds = 3.0`, `minFloor = 0.001`).
  - Speech onset: `rms > max(0.01, floor * 3.0)` for `0.15 s` (`ratioPlaying = 6.0`,
    `onsetPlayingSeconds = 0.35` when full-duplex barge-in is enabled).
  - Sustaining threshold: `max(0.005, floor * 1.5)` (`keepRatio = 1.5` so quieter syllables stay
    voiced).
  - End-of-speech pause (`hangoverSeconds`): defaults to `0.8 s`, adjustable `0.5 s` – `4.0 s`.
  - Preroll: `0.3 s` circular PCM ring buffer (9,600 bytes) prepended when speech triggers.
  - Discards utterances with `< 0.3 s` voiced audio; caps max utterance at `30 s`.
- Keeping VAD local on the client avoids streaming continuous silence over mobile radio and battery.

### Mobile hands-free capture and playback

With the default half-duplex setting, HomeChat stops recording during a turn,
waits 250 ms after the reply to avoid room echo, then resumes listening.
With voice barge-in enabled, it keeps recording during playback and requests
echo cancellation and noise suppression. **Stop** and **Hold to talk** can
interrupt a reply in either mode. A quick tap that interrupts a reply without
starting a recording returns hands-free to listening.

On Android, [the recorder](../lib/audio/audio_recorder_service.dart) selects
the route based on the devices Android exposes.

- A Bluetooth headset or car with a voice route uses `VOICE_COMMUNICATION`,
  `MODE_IN_COMMUNICATION` and `USAGE_VOICE_COMMUNICATION`. HomeChat prefers
  LE Audio over classic SCO and leaves speakerphone off. In half-duplex and
  push-to-talk, stopping capture keeps the Bluetooth route for the reply.
  This avoids switching to a projected media output that can be silent on
  Android Auto. Completion or interruption releases the held route.
- With only the phone connected, half-duplex uses `MIC`, `MODE_NORMAL` and
  `USAGE_MEDIA`. Full-duplex uses the voice communication path and enables
  speakerphone. Wired headsets keep their own output.
- Media-only devices without a headset mic use media playback and the
  available microphone. Standalone media replies renew audio focus when
  the first speech packet arrives.

The [controller](../lib/state/chat_controller.dart) listens for Android audio
focus changes across hands-free, push-to-talk and typed replies. Temporary
loss pauses ongoing speech until focus returns. Permanent loss cancels the
turn so later speech packets cannot restart playback. Turning off hands-free
stops capture immediately and preserves the current reply's route and focus
until it ends. Turning it on during a reply defers capture until playback ends.

The Android foreground service keeps hands-free available across app switches.
It requests notification and phone status permissions. A detected phone call
interrupts speech and releases the microphone. Typed drafts stay in the input
field while sending is disabled. When the call ends, the controller waits
600 ms for the car route to settle before resuming if hands-free is still on.

On iOS, both modes use `AVAudioSession` with `.playAndRecord`, `.voiceChat`,
`.defaultToSpeaker`, `.allowBluetooth` and `.allowBluetoothA2dp`.

---

## 8. Next Steps

- **Deploy `server/`**: Use a [server release](release.md#server-container-image) or build `server/Dockerfile`, configure Zitadel Web + Native PKCE apps, and
  deploy 2+ replicas behind `vchat.homelab.xiehang.com`.
- **MCP tool calling**: Plug `github.com/modelcontextprotocol/go-sdk` into `server/internal/turn/`
  via `Orchestrator.SetToolExecutor` and `VCHAT_MCP_CONFIG` (clients can render
  `tool_call` status events).

---

## 9. Development Lessons & Tricky Edge Cases

### 9.1 Android Emulator (`ranchu`) audio issues
- **Virtual mic disabled by default**: The emulator delivers silence until you open **Extended
  Controls (`⋯` on the right toolbar) → Microphone → Virtual microphone uses host audio input**, and
  grant macOS Microphone permission to the terminal/`qemu-system-aarch64`.
- **No hardware AEC**: On an emulator, Mac speaker output bleeds directly into the Mac mic.
  Full-duplex hands-free triggers an echo self-interruption loop unless headphones are used or
  half-duplex mode is active.
- **`TinyalsaSource` `pcm_readi` I/O errors**: Running `AudioRecord` (`VOICE_COMMUNICATION`)
  concurrently with `AudioTrack` teardown on the emulator's `ranchu` audio HAL causes
  `pcm_readi failed with I/O error (-1)` and injects 16 ms silence blocks mid-speech (causing early
  VAD cutoffs and sometimes wedging the mic stream into pure digital zeros). Switching half-duplex
  to `AudioSource.mic` + `MODE_NORMAL`, pausing capture during playback, handling `_micSub`
  `onDone` with rate-limited auto-recovery, and auto-reopening on sustained exact-zero silence
  resolved this.
- **Stale macOS CoreAudio output**: Changing macOS output devices or Bluetooth profiles while the
  Android emulator is running can mute emulator output even while `AudioTrack` delivers frames at
  max volume; cold-booting with `emulator @<avd> -no-snapshot-load` after selecting the Mac output
  device fixes it.
- **iOS Simulator comparison**: The iOS Simulator hooks directly into macOS CoreAudio and behaves
  much more cleanly for mic capture and playback (no dropped frames), though it still lacks
  calibrated phone-speaker hardware AEC for loudspeaker barge-in.

### 9.2 Why we replaced `flutter_pcm_sound` with a custom native bridge
We initially used `flutter_pcm_sound: ^3.3.3` for streaming 24 kHz PCM playback, but hit four
platform issues:
1. **Android `USAGE_MEDIA` hardcoding**: Its Java `AudioTrack` hardcoded `USAGE_MEDIA`, bypassing
   Android hardware AEC during full-duplex voice chat.
2. **Android SDK 33 metadata mismatch**: Its Gradle file hardcoded `compileSdkVersion 33`, failing
   AndroidX AAR metadata checks under Flutter 3.50 without a root `build.gradle.kts` hack.
3. **iOS earpiece routing bug**: Its Objective-C `setup` called
   `[[AVAudioSession sharedInstance] setCategory:category error:&error]` *without* category options,
   clearing `defaultToSpeaker` and routing loudspeaker audio to the earpiece.
4. **No Swift Package Manager support**: Triggered deprecation warnings on Flutter 3.50 iOS builds.

Replacing it with ~200 lines each of Kotlin ([`VoicePcmPlayer.kt`](../android/app/src/main/kotlin/com/xiehang/home_chat/VoicePcmPlayer.kt))
and Swift ([`AppDelegate.swift`](../ios/Runner/AppDelegate.swift))
fixed all four issues at once and gave exact `.dataPlayedBack` completion callbacks on iOS.

### 9.3 Playback drain deadlock (`finishStream()`)
In an early version, if the native audio buffer finished draining and fired its `onDrained` callback
*before* `ChatController` reached `await _pcmPlayer.finishStream()`, `_streamFinished` was still
`false` when the callback arrived, so `finishStream()` waited forever and left `_isPlaying == true`
after Turn 1. Tracking `_nativeDrained` independently of `_streamFinished`, adding a duration-based
fallback timer, and releasing `AudioTrack` after a short 120 ms hardware tail fixed this cleanly.

### 9.4 First-time Android mic permission dialog + Hold-to-Talk race
When pressing **Hold to talk** for the first time, Android's runtime permission dialog triggers
`onPointerCancel` → `releaseTalk()` while `pressTalk()` is still awaiting `hasPermission()`. Once
permission was granted, `pressTalk()` resumed and stuck `_isManualRecording = true` with no finger
on the button. Tracking `_talkPressed` and `_startingManualRecording` guards against pointer cancel
or release during async startup.

### 9.5 Build & tooling gotchas
- **Flutter device matching**: `flutter run -d android` / `-d ios` matches device ID/name prefixes,
  not platform names (so it fails to match `emulator-5554` or iOS simulator UUIDs). The `Makefile`
  resolves device IDs via `flutter devices --machine` and auto-detects Homebrew's Android SDK at
  `/opt/homebrew/share/android-commandlinetools`.
- **Keeping secrets out of shell history and `ps`**: Instead of passing `--dart-define=...` on the
  command line, `tool/write_defines.py` merges `.env.local` and exported env vars into a `chmod 600`
  temp JSON file passed via `--dart-define-from-file` and deleted on exit.
- **Flutter 3.50 localization & `file_picker` v13**: `material_ui` exports
  `GlobalMaterialLocalizations.delegates` (required instead of `GlobalMaterialLocalizations.delegate`
  alone so Cupertino widgets also support `zh` without warnings); `file_picker` v13 replaced
  `FilePicker.platform.pickFiles` with static `FilePicker.pickFile()` and `picked.readAsBytes()`.
