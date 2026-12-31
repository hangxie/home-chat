# HomeChat

Flutter voice chat client for Android and iOS with functional parity to [`ray-images/serve/chat`](https://github.com/hangxie/ray-images/tree/main/serve/chat).

HomeChat talks directly to your OpenAI-compatible **STT**, **LLM**, and **TTS** endpoints over HTTP/HTTPS rather than going through the `serve_chat.py` proxy. See [docs/design.md](docs/design.md) for full backend API details, audio/VAD choices, and platform notes.

## Features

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

## Development

```bash
make deps           # flutter pub get
make check          # dart format check, flutter analyze, flutter test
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
