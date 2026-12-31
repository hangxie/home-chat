import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/constants.dart';
import 'http_transport.dart';
import 'settings_store.dart';

/// A single decoded 16-bit LE mono PCM audio chunk streamed from TTS.
class TtsAudioChunk {
  const TtsAudioChunk({required this.pcmBytes, required this.sampleRate});

  final Uint8List pcmBytes;
  final int sampleRate;
}

/// Direct client for the OpenAI-compatible vLLM-Omni TTS endpoint.
class TtsService {
  TtsService(this._transport);

  final HttpTransport _transport;

  /// Fetch registered voice IDs from `GET {ttsUrl}/audio/voices`.
  Future<List<String>> fetchVoices(AppSettings settings) async {
    final uri = Uri.parse('${settings.normalizedTtsUrl}/audio/voices');
    final decoded = await _transport.getJson(
      'TTS',
      uri,
      token: settings.ttsToken,
    );
    if (decoded is! Map<String, dynamic> || decoded['voices'] is! List) {
      throw const BackendException(
        'TTS',
        200,
        'TTS /audio/voices missing voices list',
      );
    }
    final rawVoices = decoded['voices'] as List;
    final voices = <String>[];
    for (final v in rawVoices) {
      if (v is! String) {
        throw const BackendException(
          'TTS',
          200,
          'TTS /audio/voices has a voice without a string id',
        );
      }
      voices.add(v);
    }
    return voices;
  }

  /// Build the JSON request payload for `POST /v1/audio/speech`.
  Map<String, dynamic> buildSpeechPayload({
    required String text,
    required String language,
    required AppSettings settings,
    String? resolvedRefAudio,
  }) {
    final payload = <String, dynamic>{
      'model': settings.ttsModel.trim().isEmpty
          ? 'tts'
          : settings.ttsModel.trim(),
      'task_type': settings.ttsTaskType.trim().isEmpty
          ? 'Base'
          : settings.ttsTaskType.trim(),
      'input': text,
      'language': language,
      'response_format': 'pcm',
      'stream_format': 'sse',
    };

    if (settings.voiceMode == VoiceMode.voiceReference) {
      if (resolvedRefAudio == null || resolvedRefAudio.trim().isEmpty) {
        throw const BackendException(
          'TTS',
          400,
          'Configure a voice reference audio clip or URL in Settings',
        );
      }
      payload['ref_audio'] = resolvedRefAudio;
      if (settings.refText.trim().isNotEmpty) {
        payload['ref_text'] = settings.refText.trim();
      }
      if (settings.xVectorOnlyMode) {
        payload['x_vector_only_mode'] = true;
      }
    } else {
      final voice = settings.selectedVoice.trim();
      if (voice.isEmpty) {
        throw const BackendException(
          'TTS',
          400,
          'Select a voice or configure a voice reference in Settings',
        );
      }
      payload['voice'] = voice;
    }

    if ((settings.ttsSpeed - 1.0).abs() > 0.001) {
      payload['speed'] = settings.ttsSpeed;
    }
    if (settings.ttsInstructions.trim().isNotEmpty) {
      payload['instructions'] = settings.ttsInstructions.trim();
    }
    if (settings.ttsSeed != null) {
      payload['seed'] = settings.ttsSeed;
    }

    return payload;
  }

  /// Stream 24 kHz 16-bit PCM chunks for a single spoken text chunk over SSE.
  ///
  /// Retries HTTP 429 and 503 every 300 ms up to 20 s (matching `run_tts()` in `serve_chat.py`).
  Stream<TtsAudioChunk> streamSpeech({
    required String text,
    required String language,
    required AppSettings settings,
    required CancelToken cancelToken,
    String? resolvedRefAudio,
  }) async* {
    final uri = Uri.parse('${settings.normalizedTtsUrl}/audio/speech');
    final bodyMap = buildSpeechPayload(
      text: text,
      language: language,
      settings: settings,
      resolvedRefAudio: resolvedRefAudio,
    );
    final bodyBytes = utf8.encode(jsonEncode(bodyMap));

    final deadline = DateTime.now().add(AppConstants.ttsBusyWait);
    late HttpClientResponse response;

    while (true) {
      try {
        response = await _transport.postStream(
          'TTS',
          uri,
          bodyBytes: bodyBytes,
          contentType: 'application/json',
          token: settings.ttsToken,
          cancelToken: cancelToken,
        );
        break;
      } on CancelledException {
        rethrow;
      } on BackendException catch (e) {
        final isBusy = e.statusCode == 429 || e.statusCode == 503;
        if (!isBusy ||
            DateTime.now().isAfter(deadline) ||
            cancelToken.isCancelled) {
          rethrow;
        }
        await HttpTransport.cancellableDelay(
          AppConstants.ttsBusyPollInterval,
          cancelToken,
        );
      }
    }

    final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
    if (contentType == null || !contentType.startsWith('text/event-stream')) {
      await response.drain<void>();
      throw BackendException(
        'TTS',
        response.statusCode,
        'answered without an event stream',
      );
    }

    final sampleRateHeader = response.headers.value('x-audio-sample-rate');
    final sampleRate =
        int.tryParse(sampleRateHeader ?? '') ?? AppConstants.ttsSampleRate;

    final controller = StreamController<String>();
    late final StreamSubscription<String> sub;

    void onCancel() {
      sub.cancel();
      if (!controller.isClosed) {
        controller.addError(const CancelledException());
        controller.close();
      }
    }

    sub = response
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          controller.add,
          onError: (Object error, StackTrace stack) {
            cancelToken.removeListener(onCancel);
            if (!controller.isClosed) {
              if (cancelToken.isCancelled) {
                controller.addError(const CancelledException());
              } else {
                controller.addError(error, stack);
              }
              controller.close();
            }
          },
          onDone: () {
            cancelToken.removeListener(onCancel);
            if (!controller.isClosed) controller.close();
          },
          cancelOnError: true,
        );
    cancelToken.addListener(onCancel);

    var finished = false;
    try {
      await for (final rawLine in controller.stream) {
        cancelToken.throwIfCancelled();
        final line = rawLine.trim();
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data.isEmpty || data == '[DONE]') continue;

        final decoded = jsonDecode(data);
        if (decoded is! Map<String, dynamic>) continue;
        final type = decoded['type'] as String?;

        if (type == 'speech.audio.delta') {
          final b64 = decoded['audio'] as String?;
          if (b64 != null && b64.isNotEmpty) {
            final pcm = base64Decode(b64);
            yield TtsAudioChunk(pcmBytes: pcm, sampleRate: sampleRate);
          }
        } else if (type == 'speech.audio.error' || type == 'error') {
          final err = decoded['error'];
          final msg = err is Map<String, dynamic>
              ? (err['message']?.toString() ?? jsonEncode(err))
              : err?.toString() ?? 'unknown TTS error';
          throw BackendException('TTS', 500, msg);
        } else if (type == 'speech.audio.done') {
          finished = true;
          break;
        }
      }
      if (!finished && !cancelToken.isCancelled) {
        throw const BackendException(
          'TTS',
          502,
          'stream ended without finishing',
        );
      }
    } finally {
      cancelToken.removeListener(onCancel);
      await sub.cancel();
    }
  }

  /// Verify TTS connectivity via `GET {ttsUrl}/audio/voices`.
  Future<String> testConnection(AppSettings settings) async {
    final voices = await fetchVoices(settings);
    if (voices.isEmpty) return 'OK (no named voices registered)';
    return 'OK (${voices.length} voices: ${voices.take(5).join(', ')}${voices.length > 5 ? ', …' : ''})';
  }
}
