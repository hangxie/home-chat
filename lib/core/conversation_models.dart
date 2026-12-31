import 'dart:convert';

import 'constants.dart';

/// Role for messages sent to the OpenAI-compatible LLM chat completions API.
enum ChatRole { user, assistant, system }

/// A single turn entry kept in the LLM conversation history.
class LlmMessage {
  const LlmMessage({required this.role, required this.content});

  final ChatRole role;
  final String content;

  Map<String, String> toJson() => {'role': role.name, 'content': content};
}

/// A visible item rendered in the chat log UI.
class ChatLogEntry {
  const ChatLogEntry({
    required this.id,
    required this.role,
    required this.text,
    this.meta = '',
    this.isError = false,
  });

  final String id;
  final ChatRole role;
  final String text;
  final String meta;
  final bool isError;

  ChatLogEntry copyWith({String? text, String? meta, bool? isError}) {
    return ChatLogEntry(
      id: id,
      role: role,
      text: text ?? this.text,
      meta: meta ?? this.meta,
      isError: isError ?? this.isError,
    );
  }
}

/// Token counts returned by the LLM (including prompt prefix cache hits).
class TokenUsage {
  const TokenUsage({
    required this.promptTokens,
    required this.completionTokens,
    this.cachedTokens,
  });

  final int promptTokens;
  final int completionTokens;
  final int? cachedTokens;

  static TokenUsage? fromJson(dynamic raw) {
    if (raw is! Map<String, dynamic>) return null;
    final prompt = raw['prompt_tokens'];
    final completion = raw['completion_tokens'];
    if (prompt is! int || completion is! int) return null;
    final details = raw['prompt_tokens_details'];
    final cached = details is Map<String, dynamic>
        ? details['cached_tokens']
        : null;
    return TokenUsage(
      promptTokens: prompt,
      completionTokens: completion,
      cachedTokens: cached is int ? cached : null,
    );
  }
}

/// Per-turn latency metrics matching `chat.html`.
class TurnTimings {
  const TurnTimings({
    this.sttSeconds,
    this.llmFirstTokenSeconds,
    this.firstAudioSeconds,
    this.llmDoneSeconds,
  });

  final double? sttSeconds;
  final double? llmFirstTokenSeconds;
  final double? firstAudioSeconds;
  final double? llmDoneSeconds;

  TurnTimings copyWith({
    double? sttSeconds,
    double? llmFirstTokenSeconds,
    double? firstAudioSeconds,
    double? llmDoneSeconds,
  }) {
    return TurnTimings(
      sttSeconds: sttSeconds ?? this.sttSeconds,
      llmFirstTokenSeconds: llmFirstTokenSeconds ?? this.llmFirstTokenSeconds,
      firstAudioSeconds: firstAudioSeconds ?? this.firstAudioSeconds,
      llmDoneSeconds: llmDoneSeconds ?? this.llmDoneSeconds,
    );
  }
}

/// Number of trailing messages compaction keeps verbatim, starting from a user message.
int keptMessageCount(List<LlmMessage> past) {
  var start = past.length - AppConstants.keepMessages;
  if (start < 0) start = 0;
  while (start < past.length && past[start].role != ChatRole.user) {
    start++;
  }
  return past.length - start;
}

/// Estimated or reported context size in tokens once [reply] joins [messages].
int estimateContextSize(
  List<LlmMessage> messages,
  String reply,
  TokenUsage? usage,
) {
  if (usage != null) {
    return usage.promptTokens + usage.completionTokens;
  }
  var totalBytes = utf8.encode(reply).length;
  for (final message in messages) {
    totalBytes += utf8.encode(message.content).length;
  }
  return totalBytes ~/ AppConstants.bytesPerToken;
}
