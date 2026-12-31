import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/constants.dart';
import '../core/conversation_models.dart';
import 'http_transport.dart';
import 'settings_store.dart';

/// Event emitted while streaming a chat completion from the LLM.
sealed class LlmStreamEvent {
  const LlmStreamEvent();
}

class LlmTextDelta extends LlmStreamEvent {
  const LlmTextDelta(this.delta);
  final String delta;
}

class LlmUsageEvent extends LlmStreamEvent {
  const LlmUsageEvent(this.usage);
  final TokenUsage usage;
}

/// Direct client for the OpenAI-compatible LLM chat completions endpoint.
class LlmService {
  LlmService(this._transport);

  final HttpTransport _transport;

  /// Stream chat completion deltas and final token usage.
  ///
  /// Matches `run_llm()` in `serve_chat.py`:
  /// - Sends `chat_template_kwargs: {enable_thinking: false}` and `stream_options: {include_usage: true}`.
  /// - Retries once after 1 s on network or 5xx failure before any token arrives.
  /// - Surfaces in-stream `event.error` and requires `[DONE]` before EOF.
  Stream<LlmStreamEvent> streamChat({
    required List<LlmMessage> messages,
    required AppSettings settings,
    required CancelToken cancelToken,
  }) async* {
    final uri = Uri.parse('${settings.normalizedLlmUrl}/chat/completions');
    final payload = _buildBody(
      settings: settings,
      messages: messages,
      stream: true,
      maxTokens: settings.llmMaxTokens,
    );

    late HttpClientResponse response;
    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        response = await _transport.postStream(
          'LLM',
          uri,
          bodyBytes: payload,
          contentType: 'application/json',
          token: settings.llmToken,
          cancelToken: cancelToken,
        );
        break;
      } on CancelledException {
        rethrow;
      } on BackendException catch (e) {
        final canRetry =
            attempt == 1 &&
            !cancelToken.isCancelled &&
            (e.statusCode == 0 || e.statusCode >= 500);
        if (!canRetry) rethrow;
        await HttpTransport.cancellableDelay(
          AppConstants.llmRetryDelay,
          cancelToken,
        );
      } catch (_) {
        if (attempt == 2 || cancelToken.isCancelled) rethrow;
        await HttpTransport.cancellableDelay(
          AppConstants.llmRetryDelay,
          cancelToken,
        );
      }
    }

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
        if (data == '[DONE]') {
          finished = true;
          break;
        }
        final decoded = jsonDecode(data);
        if (decoded is! Map<String, dynamic>) continue;
        if (decoded['error'] != null) {
          final err = decoded['error'];
          final msg = err is Map<String, dynamic>
              ? (err['message']?.toString() ?? jsonEncode(err))
              : err.toString();
          throw BackendException('LLM', 200, msg);
        }
        if (decoded['usage'] != null) {
          final usage = TokenUsage.fromJson(decoded['usage']);
          if (usage != null) yield LlmUsageEvent(usage);
        }
        final choices = decoded['choices'];
        if (choices is List && choices.isNotEmpty) {
          final first = choices.first;
          if (first is Map<String, dynamic>) {
            final delta = first['delta'];
            if (delta is Map<String, dynamic>) {
              final content = delta['content'];
              if (content is String && content.isNotEmpty) {
                yield LlmTextDelta(content);
              }
            }
          }
        }
      }
      if (!finished && !cancelToken.isCancelled) {
        throw const BackendException('LLM', 200, 'stream ended before [DONE]');
      }
    } finally {
      cancelToken.removeListener(onCancel);
      await sub.cancel();
    }
  }

  /// Fold the conversation into summary notes for background compaction.
  Future<String> summarize({
    required List<LlmMessage> messages,
    required AppSettings settings,
    required CancelToken cancelToken,
  }) async {
    final uri = Uri.parse('${settings.normalizedLlmUrl}/chat/completions');
    final allMessages = [
      ...messages,
      const LlmMessage(
        role: ChatRole.user,
        content: AppConstants.summaryRequest,
      ),
    ];
    final payload = _buildBody(
      settings: settings,
      messages: allMessages,
      stream: false,
      maxTokens: AppConstants.summaryMaxTokens,
    );

    final response = await _transport.postStream(
      'LLM',
      uri,
      bodyBytes: payload,
      contentType: 'application/json',
      token: settings.llmToken,
      cancelToken: cancelToken,
    );
    final raw = await utf8.decoder.bind(response).join();
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const BackendException('LLM', 200, 'unexpected summary payload');
    }
    final choices = decoded['choices'];
    final firstChoice = choices is List && choices.isNotEmpty
        ? choices.first
        : null;
    final message = firstChoice is Map<String, dynamic>
        ? firstChoice['message']
        : null;
    final content = message is Map<String, dynamic> ? message['content'] : null;
    if (content is! String || content.trim().isEmpty) {
      throw const BackendException('LLM', 200, 'LLM returned no summary');
    }
    return content.trim();
  }

  /// Fetch available model IDs from `GET {llmUrl}/models`.
  Future<List<String>> fetchModels(AppSettings settings) async {
    final uri = Uri.parse('${settings.normalizedLlmUrl}/models');
    final body = await _transport.getJson('LLM', uri, token: settings.llmToken);
    if (body is! Map<String, dynamic> || body['data'] is! List) {
      throw const BackendException('LLM', 200, 'LLM /models missing data list');
    }
    return (body['data'] as List)
        .whereType<Map<String, dynamic>>()
        .map((m) => m['id']?.toString() ?? '')
        .where((id) => id.isNotEmpty)
        .toList();
  }

  /// Verify LLM connectivity via `GET {llmUrl}/models`.
  Future<String> testConnection(AppSettings settings) async {
    final ids = await fetchModels(settings);
    if (ids.isNotEmpty) return 'OK (${ids.join(', ')})';
    return 'OK';
  }

  List<int> _buildBody({
    required AppSettings settings,
    required List<LlmMessage> messages,
    required bool stream,
    required int maxTokens,
  }) {
    final body = <String, dynamic>{
      'model': settings.llmModel.trim(),
      'messages': [for (final m in messages) m.toJson()],
      'stream': stream,
      'max_tokens': maxTokens,
      'chat_template_kwargs': {'enable_thinking': false},
      if (stream) 'stream_options': {'include_usage': true},
    };
    return utf8.encode(jsonEncode(body));
  }
}
