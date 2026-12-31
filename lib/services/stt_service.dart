import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'http_transport.dart';
import 'settings_store.dart';

/// Result returned by `POST /v1/audio/transcriptions`.
class TranscriptResult {
  const TranscriptResult({required this.text, this.language});

  final String text;
  final String? language;
}

/// Direct client for the OpenAI-compatible Whisper/vLLM STT endpoint.
class SttService {
  SttService(this._transport);

  final HttpTransport _transport;
  final math.Random _random = math.Random.secure();

  Future<TranscriptResult> transcribe({
    required Uint8List audioBytes,
    required AppSettings settings,
    required CancelToken cancelToken,
    String filename = 'speech.wav',
    String contentType = 'audio/wav',
  }) async {
    final boundary = _generateBoundary();
    final builder = BytesBuilder(copy: false);

    void addField(String name, String value) {
      builder.add(
        utf8.encode(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="$name"\r\n\r\n'
          '$value\r\n',
        ),
      );
    }

    addField('response_format', 'verbose_json');
    addField(
      'model',
      settings.sttModel.trim().isEmpty ? 'whisper' : settings.sttModel.trim(),
    );
    builder.add(
      utf8.encode(
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="file"; filename="$filename"\r\n'
        'Content-Type: $contentType\r\n\r\n',
      ),
    );
    builder.add(audioBytes);
    builder.add(utf8.encode('\r\n--$boundary--\r\n'));

    final uri = Uri.parse('${settings.normalizedSttUrl}/audio/transcriptions');
    final response = await _transport.postStream(
      'STT',
      uri,
      bodyBytes: builder.takeBytes(),
      contentType: 'multipart/form-data; boundary=$boundary',
      token: settings.sttToken,
      cancelToken: cancelToken,
    );

    final completer = Completer<String>();
    final chunks = <int>[];
    late final StreamSubscription<List<int>> sub;

    void onCancel() {
      sub.cancel();
      if (!completer.isCompleted) {
        completer.completeError(const CancelledException());
      }
    }

    sub = response.listen(
      chunks.addAll,
      onError: (Object error, StackTrace stack) {
        cancelToken.removeListener(onCancel);
        if (!completer.isCompleted) {
          if (cancelToken.isCancelled) {
            completer.completeError(const CancelledException());
          } else {
            completer.completeError(error, stack);
          }
        }
      },
      onDone: () {
        cancelToken.removeListener(onCancel);
        if (!completer.isCompleted) {
          completer.complete(utf8.decode(chunks, allowMalformed: true));
        }
      },
      cancelOnError: true,
    );
    cancelToken.addListener(onCancel);

    final raw = await completer.future;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const BackendException('STT', 200, 'unexpected response payload');
    }
    final text = (decoded['text'] as String? ?? '').trim();
    final language = decoded['language'] as String?;
    return TranscriptResult(text: text, language: language);
  }

  /// Verify STT connectivity via `GET {sttUrl}/models`.
  Future<String> testConnection(AppSettings settings) async {
    final uri = Uri.parse('${settings.normalizedSttUrl}/models');
    final body = await _transport.getJson('STT', uri, token: settings.sttToken);
    if (body is Map<String, dynamic> && body['data'] is List) {
      final ids = (body['data'] as List)
          .whereType<Map<String, dynamic>>()
          .map((m) => m['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList();
      if (ids.isNotEmpty) return 'OK (${ids.join(', ')})';
    }
    return 'OK';
  }

  String _generateBoundary() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
