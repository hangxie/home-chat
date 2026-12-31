import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/conversation_models.dart';

void main() {
  group('conversation compaction helpers', () {
    test('keptMessageCount aligns to user message boundary', () {
      const history = [
        LlmMessage(role: ChatRole.user, content: 'u1'),
        LlmMessage(role: ChatRole.assistant, content: 'a1'),
        LlmMessage(role: ChatRole.user, content: 'u2'),
        LlmMessage(role: ChatRole.assistant, content: 'a2'),
        LlmMessage(role: ChatRole.user, content: 'u3'),
        LlmMessage(role: ChatRole.assistant, content: 'a3'),
      ];
      expect(keptMessageCount(history), 4);

      // Odd tail starting on assistant advances to next user message.
      const oddHistory = [
        LlmMessage(role: ChatRole.user, content: 'u1'),
        LlmMessage(role: ChatRole.assistant, content: 'a1'),
        LlmMessage(role: ChatRole.user, content: 'u2'),
        LlmMessage(role: ChatRole.assistant, content: 'a2'),
        LlmMessage(role: ChatRole.user, content: 'u3'),
      ];
      expect(keptMessageCount(oddHistory), 3);
    });

    test(
      'estimateContextSize uses LLM usage when available, else byte estimate',
      () {
        const messages = [LlmMessage(role: ChatRole.user, content: '123456')];
        expect(
          estimateContextSize(
            messages,
            '123',
            const TokenUsage(
              promptTokens: 100,
              completionTokens: 25,
              cachedTokens: 80,
            ),
          ),
          125,
        );
        expect(estimateContextSize(messages, '123', null), 3);
      },
    );
  });
}
