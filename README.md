# HomeChat

HomeChat includes a Go server with an embedded web client and a Flutter app for Android and iOS. The web client connects to the server over WebSocket. The mobile app still connects directly to the three backend services. The [design and protocol specification](docs/design.md) covers the server and the planned mobile migration.

## Server and web client

[Server releases](https://github.com/hangxie/home-chat/releases) tagged `server/vX.Y.Z` include standalone `home-chat-linux-amd64` (x86-64) and `home-chat-linux-arm64` (AArch64) executables. Download the matching file and `SHA256SUMS` from the same release. For example, on x86-64 run the following commands from the download directory. Configure the backend URLs as shown below.

```bash
sha256sum --check --ignore-missing SHA256SUMS
chmod +x home-chat-linux-amd64
VCHAT_LISTEN_ADDR=127.0.0.1:8090 ./home-chat-linux-amd64
```

The web client is embedded. Install FFmpeg for Opus encoding or use PCM without it. Run `make server-binaries` to build both Linux executables and their checksums in `build/server/`.

The [Go server](server/) serves the [web client](server/web/) and coordinates speech recognition, chat completions, and speech synthesis. It streams audio over `/api/ws` using Ogg Opus or PCM.

For local development with Go 1.26, start the server on a separate port from the LLM service.

```bash
export VCHAT_LISTEN_ADDR=127.0.0.1:8090
export VCHAT_STT_URL=http://localhost:5005/v1
export VCHAT_LLM_URL=http://localhost:8080/v1
export VCHAT_TTS_URL=http://localhost:5004/v1
export VCHAT_VOICE=anna
make server-run
```

The web Speed slider applies to the next turn. With FFmpeg installed, HomeChat adjusts speech speed while streaming PCM or Opus. Without FFmpeg, custom speeds use non-streaming TTS per sentence chunk.

Open [the web client](http://localhost:8090/) and allow microphone access. This local example runs without authentication. See [Zitadel OIDC](docs/design.md#2-authentication-zitadel-oidc) and the [server configuration](server/internal/config/config.go) for deployment options.

Hands-free keeps the microphone open to detect interruptions and filters low-frequency rumble. The meter shows microphone activity even when the detector rejects background noise.

For browser login set `VCHAT_OIDC_ISSUER` and `VCHAT_OIDC_WEB_CLIENT_ID`. Bearer authentication requires JWT access tokens and the Zitadel project ID of the backend API in `VCHAT_OIDC_AUDIENCE`. Mobile clients should request the scopes from `/api/config`, including the [Zitadel project audience scope](https://zitadel.com/docs/apis/openidoauth/scopes). Voice references accept uploaded clips up to 8 MiB. The web client reuses the clip on the same connection.

Run `make server-check` with Node.js and Go installed to check the web client, verify formatting, vet the code, run Go tests with the race detector, and verify the server builds without CGO.

Build the container from source with `docker build -t home-chat ./server`. This build reports `devel` because the Docker context excludes Git metadata.

To package a Git-stamped executable, run the following commands. For an ARM64 image, replace `linux/amd64` with `linux/arm64`. The builder must be able to run ARM64 commands, either on an ARM64 host or through [emulation such as QEMU](https://docs.docker.com/build/building/multi-platform/#qemu).

```bash
make server-binaries
docker build --platform linux/amd64 -f server/Dockerfile --build-arg BINARY_SOURCE=prebuilt -t home-chat build/server
```

[Server releases](docs/release.md#server-container-image) publish the server and embedded web client together as `ghcr.io/hangxie/home-chat:X.Y.Z` for Linux amd64. Pass backend URLs and credentials at runtime. Use addresses reachable from inside the container.

### Logs and monitoring

`make server-run` prints the log path at startup and streams output to both the terminal and a new `build/server-YYYYMMDD-HHMMSS-PID.log` file. These files are owner-only and ignored by Git. They accumulate until you remove them or clean the build directory. The standalone binary and container still log to stderr.

Set `VCHAT_LOG_LEVEL` or its fallback `CHAT_LOG_LEVEL` before starting the server. The file captures the same level as the terminal, so enable trace before reproducing an issue.

```bash
VCHAT_LOG_LEVEL=debug make server-run
```

| Level | What you see |
| --- | --- |
| `info` (default) | Connections, turn starts, cancellation requests, outcomes, audio sizes, and elapsed time |
| `debug` | Direction, operation, payload sizes, HTTP status, retries, response headers, first byte, stream duration, token counts and audio chunks |
| `trace` | All debug events, individual text and audio frame sizes, and a `round trip` summary with per-peer call counts, sizes and timings |
| `warn` or `error` | Warnings and errors, or errors only |

To isolate backend calls and turn summaries, run the following command. Trace includes events labeled `DEBUG`.

```bash
VCHAT_LOG_LEVEL=trace make server-run 2>&1 | grep -E 'HomeChat starting|HomeChat listening|peer=(stt|llm|tts)|round trip'
```

Run `VCHAT_LOG_LEVEL=trace make server-run` and follow one voice turn by its server-generated `trace_id`. Look for `from=client to=server`, then the STT, LLM and TTS exchanges, and `from=server to=client`. The server forwards the same ID to peers in `X-Request-ID`. The connection's `request_id` stays the same across turns. Each new turn gets a fresh trace.

The final `round trip` measures time from receipt of `turn.start` through the final server write. It excludes microphone capture and playback on the client. LLM and TTS calls can overlap, so their durations need not sum to the elapsed time. For interruptions, look for `received turn.cancel` followed by a new `turn.start`. Speech detection happens in the browser. Logs omit conversation text, audio contents, credentials and query strings.

The server logs its version at startup at INFO level. The web header reads `/api/config` and shows the release version or a short commit ID. An asterisk indicates local changes. Hover over the version or commit ID for the full server version. You can also read it from the `version` field in `/health` or the `vchat_build_info` gauge in `/metrics`.

Both monitoring endpoints are public, including when OIDC is enabled. Restrict `/metrics` at the ingress if aggregate usage should stay private.

```bash
curl -fsS http://127.0.0.1:8090/health
curl -fsS http://127.0.0.1:8090/metrics
```

## Flutter mobile app

### Features

- **Direct STT → LLM → TTS pipeline**:
  - **STT**: `POST /v1/audio/transcriptions` (`verbose_json`, 16 kHz mono WAV upload).
  - **LLM**: `GET /v1/models` auto-discovery and `POST /v1/chat/completions` (SSE streaming, `enable_thinking: false`, prompt cache usage reporting, 5xx retry before first token, background conversation compaction).
  - **TTS**: `GET /v1/audio/voices` and `POST /v1/audio/speech` (SSE 24 kHz 16-bit PCM streaming per sentence chunk, 429/503 busy retry, server voice or zero-shot voice reference cloning via `ref_audio` + `ref_text`).
- **Voice Chat UX**:
  - **Hold to talk** (push-to-talk with instant barge-in and `< 0.3 s` short-press guard).
  - **Hands-free mode** with adaptive energy VAD, 0.3 s preroll ring buffer, configurable silence pause timeout (`0.8 s` default), echo-safe half-duplex default with opt-in full-duplex voice barge-in (hardware AEC on physical Android/iOS), live audio level meter, and screen wake-lock.
  - **Typed text input** alongside voice turns.
  - **English & Chinese UI** (defaults to system language, switchable live in Settings).
  - **Per-turn latency & token captions** (STT time/size, first token, first audio, LLM done, PCM bytes, prompt/cached tokens, interrupted marker).
- **Settings**:
  - **Server Voice** picker or **Voice Reference** (record a clip in-app, pick an audio file, or enter a URL; optional one-tap STT auto-transcription for `ref_text`; `x_vector_only_mode`; advanced `task_type`, `speed`, `instructions`, `seed`).
  - **System prompt** editor, `max_tokens`, compaction threshold (`context_tokens`), and summary preview.
  - **Per-service URLs, models, and Bearer tokens** (tokens stored in device secure storage via Keychain / encrypted Android storage) with connection test buttons.

### Development

```bash
make deps           # flutter pub get
make check          # Flutter and Go formatting, analysis, and tests
make run-android    # run on connected Android device or emulator
make run-ios        # run on connected iOS device or simulator
make build-ios-sim  # iOS simulator build
make build-apk      # Android release APK
```

You can pre-populate default endpoints and tokens from exported environment variables (supporting both `STT_*` / `LLM_*` / `TTS_*` / `VOICE` and `ray-images`'s `CHAT_*` names) or from a gitignored `.env.local` file (`ENV_FILE=.env.local`). The `Makefile` passes them via a temporary `chmod 600` file with `--dart-define-from-file`, so tokens never appear in command-line arguments or process listings:

```bash
export CHAT_STT_URL=https://stt.example/v1
export CHAT_STT_TOKEN=...
export CHAT_LLM_URL=https://llm.example/v1
export CHAT_LLM_TOKEN=...
export CHAT_TTS_URL=https://tts.example/v1
export CHAT_TTS_TOKEN=...
make run-android
```

Or store the same `KEY=VALUE` lines in `.env.local` (gitignored) and run `make run-android` / `make run-ios`.
