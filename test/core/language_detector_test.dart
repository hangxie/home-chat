import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/constants.dart';
import 'package:home_chat/core/language_detector.dart';

void main() {
  group('language detection & prompts', () {
    test('prefers unambiguous script over STT detected language', () {
      expect(replyLanguage('こんにちは', detected: 'en'), 'japanese');
      expect(replyLanguage('안녕하세요', detected: 'en'), 'korean');
      expect(replyLanguage('今天天气不错', detected: 'en'), 'chinese');
    });

    test('maps whisper codes to full names and handles unknown/empty', () {
      expect(replyLanguage('Bonjour', detected: 'fr'), 'french');
      expect(replyLanguage('Hello', detected: 'english'), 'english');
      expect(replyLanguage('Hello', detected: null), isNull);
    });

    test('maps reply language to supported TTS language or auto', () {
      expect(ttsLanguageFor('chinese'), 'chinese');
      expect(ttsLanguageFor('english'), 'english');
      expect(ttsLanguageFor('vietnamese'), 'auto');
      expect(ttsLanguageFor(null), 'auto');
    });

    test('builds prefix-cache-friendly system and user messages', () {
      final sysDefault = buildSystemMessage('', '');
      expect(sysDefault, contains(AppConstants.defaultSystemPrompt));
      expect(sysDefault, contains(AppConstants.languageRule));
      expect(sysDefault, isNot(contains(AppConstants.summaryHeading)));

      final sysWithSummary = buildSystemMessage('Custom prompt', 'Notes here.');
      expect(
        sysWithSummary,
        'Custom prompt\n${AppConstants.languageRule}\n\n${AppConstants.summaryHeading}\nNotes here.',
      );

      expect(
        buildUserMessage('Hello', 'english'),
        'Hello\n\n(Reply in English.)',
      );
      expect(buildUserMessage('Hello', null), 'Hello');
    });
  });
}
