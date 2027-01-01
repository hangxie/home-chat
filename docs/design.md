# HomeChat Design Document

HomeChat is a Flutter (Android + iOS) voice chat client with functional parity to
[`hangxie/ray-images/serve/chat`](https://github.com/hangxie/ray-images/tree/main/serve/chat).
Instead of calling the CPU `serve_chat.py` proxy, HomeChat runs the turn orchestration pipeline
directly on the device and talks to three OpenAI-compatible HTTP/HTTPS services: **STT**, **LLM**,
and **TTS**.

---

## 1. Architecture Overview

```mermaid
flowchart TD
  Mic["Mic 16 kHz Int16 PCM<br/>(record)"] --> VAD["VAD + 0.3 s Preroll<br/>or Hold-to-Talk"]
  VAD -->|"16 kHz WAV (speech.wav)"| STT["STT Engine<br/>POST /audio/transcriptions"]
  STT -->|"text + language"| Ctrl["ChatController<br/>Language rule, History, Compaction"]
  Text["Typed Text"] --> Ctrl
  Ctrl -->|"messages (JSON)"| LLM["LLM Engine<br/>POST /chat/completions"]
  LLM -->|"delta tokens"| UI["Chat Screen"]
  LLM -->|"delta tokens"| Chunk["TextChunker<br/>Markdown & emoji stripper"]
  Chunk -->|"spoken chunks (FIFO)"| TTS["TTS Engine<br/>POST /audio/speech (SSE PCM)"]
  TTS -->|"24 kHz Int16 PCM"| Player["Native PCM Player<br/>Android AudioTrack / iOS AVAudioEngine"]
  Player --> Speaker["Speaker / Headset"]
```

### Code layout
- `lib/core/` — Pure-Dart domain logic with zero Flutter plugin dependencies (`text_chunker.dart`,
  `language_detector.dart`, `vad_detector.dart`, `wav_encoder.dart`, `conversation_models.dart`,
  `constants.dart`).
- `lib/services/` — Persistent `dart:io` HTTP transport, direct STT/LLM/TTS clients, and
  `SettingsStore` (`SharedPreferences` + `FlutterSecureStorage`).
- `lib/audio/` — Microphone capture (`record`), OS audio session (`audio_session`), and Dart
  wrapper for the custom native PCM playback MethodChannel (`com.xiehang.home_chat/pcm_player`).
- `lib/state/` — `ChatController` orchestrating turns, barge-in, hands-free VAD, and background
  compaction.
- `lib/ui/` & `lib/l10n/` — Material 3 `ChatScreen`, `SettingsScreen`, and English/Chinese (`en`/`zh`)
  localization.
- `android/.../VoicePcmPlayer.kt` & `ios/Runner/AppDelegate.swift` — Thin native 24 kHz PCM audio
  output bridges.

---

## 2. Backend APIs & Parameter Choices

All three backends follow OpenAI-compatible REST conventions. Each service is configured with its
own base URL (including `/v1`), model name, and optional Bearer token.

### Common HTTP transport (`lib/services/http_transport.dart`)
- **Persistent keep-alive pool**: One shared `dart:io` `HttpClient` (`maxConnectionsPerHost = 8`,
  `idleTimeout = 60 s`, `connectionTimeout = 10 s`) avoids paying TCP + TLS handshakes on every STT
  call and per-sentence TTS chunk. `getJson` uses a `15 s` timeout, and `postStream` uses a `120 s`
  timeout covering opening the request and receiving response headers (not reading the streaming
  response/SSE body).
- **Authentication**: If a service's Bearer token is non-empty, sends
  `Authorization: Bearer <token>`. When empty/unset, omits the `Authorization` header completely.
  Tokens are stored in `FlutterSecureStorage` (Android encrypted storage / iOS Keychain).
- **No redirect following**: `request.followRedirects = false` on all calls. Gateways that redirect
  unauthenticated requests (302/307 to an OIDC login page) surface immediately as a clear error
  instead of returning HTML that fails JSON decoding.
- **Cancellation**: Each turn creates a `CancelToken`. Calling `interrupt()` (barge-in or Stop)
  cancels the token, immediately calling `request.abort()` on in-flight requests and cancelling
  response stream subscriptions so the backend stops generating.

---

### 2.1 Speech-to-Text (STT) — `lib/services/stt_service.dart`

| Endpoint | Method | Purpose |
| --- | --- | --- |
| `{sttUrl}/audio/transcriptions` | `POST` | Transcribe recorded user utterance (or Settings voice-reference clip) |
| `{sttUrl}/models` | `GET` | Connectivity check in Settings |

#### Request format & parameters
- **Content-Type**: `multipart/form-data`
- **Fields**:
  - `response_format`: `verbose_json` (returns both `text` and Whisper's detected `language`)
  - `model`: configured STT model (default `whisper`)
  - `file`: `speech.wav` (`audio/wav`)
- **Audio format chosen — 16 kHz, 16-bit LE mono WAV (not Opus/WebM)**:
  - Hands-free VAD and the live audio level meter already consume a continuous raw 16 kHz 16-bit mono
    PCM stream from `record`, and hands-free maintains a 0.3 s circular PCM preroll ring buffer so
    the opening syllable is never clipped.
  - Packaging the captured PCM chunks with a 44-byte RIFF/WAVE header (`lib/core/wav_encoder.dart`)
    avoids platform-specific Opus/M4A encoding overhead and muxer quirks while remaining small
    (~32 kB/s, i.e. ~160 kB for a 5 s utterance) and natively accepted by Whisper / vLLM-Omni STT.
  - Push-to-talk discards recordings shorter than `0.3 s`.

---

### 2.2 Large Language Model (LLM) — `lib/services/llm_service.dart`

| Endpoint | Method | Purpose |
| --- | --- | --- |
| `{llmUrl}/models` | `GET` | Auto-discover served models and populate Settings model dropdown |
| `{llmUrl}/chat/completions` | `POST` | Stream assistant reply (`stream: true`) and background compaction (`stream: false`) |

#### Model discovery
- On app startup, whenever `llmUrl`/`llmToken` changes, or before a turn if `llmModel` is blank,
  HomeChat queries `GET {llmUrl}/models`.
- If the configured model is empty or no longer in the server's `data[].id` list, the first served
  model is selected automatically and persisted. Explicit valid selections are preserved.

#### Streaming chat request body
```json
{
  "model": "<selected model>",
  "messages": [
    {"role": "system", "content": "<system prompt + language rule + optional summary>"},
    "...history...",
    {"role": "user", "content": "<text>\n\n(Reply in <Language>.)"}
  ],
  "stream": true,
  "max_tokens": 512,
  "chat_template_kwargs": {"enable_thinking": false},
  "stream_options": {"include_usage": true}
}
```

#### Key parameter & prompt choices
- **`chat_template_kwargs.enable_thinking: false`**: Disables reasoning/thinking tokens on hybrid
  thinking models (e.g. Qwen3/3.5) that would otherwise introduce a multi-second silent pause before
  the first spoken sentence.
- **`stream_options.include_usage: true`**: Requests `prompt_tokens`, `completion_tokens`, and
  `prompt_tokens_details.cached_tokens` on the final SSE frame for the UI caption and compaction
  trigger.
- **Prefix-cache-friendly prompt layout** (`lib/core/language_detector.dart`):
  - The `system` message stays byte-for-byte identical across turns (until the user edits the system
    prompt or compaction updates the summary) so KV/prefix caches stay warm.
  - Reply language is detected from unambiguous script first (Kana → `japanese`, Hangul → `korean`,
    Han → `chinese`), falling back to Whisper's detected language. It is appended to the end of the
    latest `user` message as `(Reply in <Language>.)`, which leaves all earlier cached turns intact.
- **Retry & stream validation**:
  - Retries once after `1 s` around `_transport.postStream(...)` on connection error or HTTP `>= 500`
    (never retries 4xx, cancelled turns, or mid-stream failures after HTTP 200).
  - Surfaces in-stream `event.error` frames (as llama.cpp / LiteLLM emit after HTTP 200) and fails
    if EOF arrives before `data: [DONE]`.

#### Background conversation compaction
- After each completed turn, estimates context size from `usage.prompt_tokens + completion_tokens`
  (or `utf8Bytes / 3` when the LLM omits usage).
- When context size reaches `contextTokens` (default `16384`), runs a non-streaming
  `POST {llmUrl}/chat/completions` (`stream: false`, `max_tokens: 1024`) appending
  `AppConstants.summaryRequest` to the exact conversation prefix so the cache serves the compaction
  prompt too.
- Keeps the last `4` messages verbatim (aligned forward to a `user` message boundary) and folds
  older turns into the summary section of the system message. Guarded by a `conversationId` counter
  so compaction results from before a **New conversation** tap are discarded.

---

### 2.3 Text-to-Speech (TTS) — `lib/services/tts_service.dart`

| Endpoint | Method | Purpose |
| --- | --- | --- |
| `{ttsUrl}/audio/voices` | `GET` | Fetch registered named voices (`{"voices": [...]}`) |
| `{ttsUrl}/audio/speech` | `POST` | Stream 24 kHz PCM audio over SSE for each sentence chunk |

#### Streaming sentence chunking (`lib/core/text_chunker.dart`)
- As LLM deltas arrive, `TextChunker.feed()` scans and splits the raw buffer first on:
  - CJK/newline hard stops (`。！？；…\n`),
  - ASCII sentence stops (`.!?;`) followed by whitespace (keeping decimals like `3.14` intact),
  - Pause punctuation (`，,、：:`) after `12` characters on the first chunk (for faster time-to-first-audio)
    and `150` characters thereafter.
- Each candidate slice is checked with `spoken(slice).length >= 2` and cleaned via `spoken()` —
  stripping Markdown links, bare URLs, headings/bullets, formatting symbols (`` *_`~#|> ``), and
  emoji — before emitting into an async FIFO queue synthesized sequentially by the TTS worker while
  the LLM continues generating.

#### Request body & audio format choice
```json
{
  "model": "tts",
  "task_type": "Base",
  "input": "<spoken chunk>",
  "language": "english | chinese | ... | auto",
  "response_format": "pcm",
  "stream_format": "sse",
  "voice": "<named voice>"
}
```
- **Audio format chosen — raw 24 kHz 16-bit LE mono PCM over SSE (not Opus, WAV, or MP3)**:
  - vLLM-Omni's `/v1/audio/speech` streams only `pcm` and `wav` (`vllm-omni#2461` closed streamed
    Opus as not planned).
  - In `ray-images`, `serve_chat.py` optionally transcodes PCM to Ogg Opus on the CPU replica to
    save browser bandwidth. Because HomeChat talks directly to the TTS engine with no CPU proxy in
    between, it requests `response_format: "pcm"` + `stream_format: "sse"` directly.
  - Raw PCM avoids per-chunk WAV headers and MP3 frame-padding clicks/gaps between sentences.
  - Sample rate defaults to `24000` Hz (honoring `X-Audio-Sample-Rate` header if present).
- **Voice modes** (mutually exclusive):
  - **Server Voice** (default): sends `"voice": "<selectedVoice>"`.
  - **Voice Reference (zero-shot cloning)**: omits `voice` and sends `"ref_audio"` (either a
    `data:<mime>;base64,...` URI encoded from an in-app recording or picked audio file, or an
    HTTP/file URL), optional `"ref_text"` (can be populated via one-tap STT transcription in
    Settings), and optional `"x_vector_only_mode": true`.
- **Optional overrides**: `speed` (omitted when `1.0`), `instructions`, and `seed` are only included
  when explicitly configured.
- **Language mapping**: Passed verbatim when in `ttsLanguages` (`english`, `chinese`, `japanese`,
  `korean`, `german`, `french`, `russian`, `portuguese`, `spanish`, `italian`), otherwise `"auto"`.
- **Busy retry**: Retries HTTP `429` and `503` every `300 ms` up to `20 s` (aborts immediately on
  `CancelToken`).

---

## 3. Audio Pipeline, VAD & Turn-Taking

### Hands-free VAD (`lib/core/vad_detector.dart`)
- Direct port of `chat.html`'s adaptive energy VAD on 16 kHz mono 16-bit PCM:
  - Adaptive noise floor (`floorDownSeconds = 0.3`, `floorUpSeconds = 3.0`, `minFloor = 0.001`).
  - Speech onset: `rms > max(0.01, floor * 3.0)` for `0.15 s` (`ratioPlaying = 6.0`,
    `onsetPlayingSeconds = 0.35` when full-duplex barge-in is enabled).
  - Sustaining threshold: `max(0.005, floor * 1.5)` (`keepRatio = 1.5` so quieter syllables stay
    voiced).
  - End-of-speech pause (`hangoverSeconds`): defaults to `0.8 s` (matching `chat.html`) and is
    adjustable from `0.5 s` to `4.0 s` in Settings.
  - Preroll: `0.3 s` circular PCM ring buffer (9,600 bytes) prepended when speech triggers.
  - Discards utterances with `< 0.3 s` voiced audio; caps max utterance at `30 s`.

### Hands-free capture and playback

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

## 4. Development Lessons & Tricky Edge Cases

### 4.1 Android Emulator (`ranchu`) audio issues
- **Virtual mic disabled by default**: The emulator delivers silence until you open **Extended
  Controls (`⋯` on the right toolbar) → Microphone → Virtual microphone uses host audio input**, and
  grant macOS Microphone permission to the terminal/`qemu-system-aarch64`.
- **No hardware AEC**: On an emulator, Mac speaker output bleeds directly into the Mac mic. Full-duplex
  hands-free triggers an echo self-interruption loop unless headphones are used or half-duplex mode
  is active.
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

### 4.2 Why we replaced `flutter_pcm_sound` with a custom native bridge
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

### 4.3 Playback drain deadlock (`finishStream()`)
In an early version, if the native audio buffer finished draining and fired its `onDrained` callback
*before* `ChatController` reached `await _pcmPlayer.finishStream()`, `_streamFinished` was still
`false` when the callback arrived, so `finishStream()` waited forever and left `_isPlaying == true`
after Turn 1. Tracking `_nativeDrained` independently of `_streamFinished`, adding a duration-based
fallback timer, and releasing `AudioTrack` after a short 120 ms hardware tail fixed this cleanly.

### 4.4 First-time Android mic permission dialog + Hold-to-Talk race
When pressing **Hold to talk** for the first time, Android's runtime permission dialog triggers
`onPointerCancel` → `releaseTalk()` while `pressTalk()` is still awaiting `hasPermission()`. Once
permission was granted, `pressTalk()` resumed and stuck `_isManualRecording = true` with no finger
on the button. Tracking `_talkPressed` and `_startingManualRecording` guards against pointer cancel
or release during async startup.

### 4.5 Build & tooling gotchas
- **Flutter device matching**: `flutter run -d android` / `-d ios` matches device ID/name prefixes,
  not platform names (so it fails to match `emulator-5554` or iOS simulator UUIDs). The `Makefile`
  resolves device IDs via `flutter devices --machine` and auto-detects Homebrew's Android SDK at
  `/opt/homebrew/share/android-commandlinetools`.
- **Keeping tokens out of shell history and `ps`**: Instead of passing `--dart-define=STT_TOKEN=...`
  on the command line, `tool/write_defines.py` merges `.env.local` and exported env vars (including
  `ray-images`'s `CHAT_*` names) into a `chmod 600` temp JSON file passed via
  `--dart-define-from-file` and deleted on exit.
- **Flutter 3.50 localization & `file_picker` v13**: `material_ui` exports
  `GlobalMaterialLocalizations.delegates` (required instead of `GlobalMaterialLocalizations.delegate`
  alone so Cupertino widgets also support `zh` without warnings); `file_picker` v13 replaced
  `FilePicker.platform.pickFiles` with static `FilePicker.pickFile()` and `picked.readAsBytes()`.
