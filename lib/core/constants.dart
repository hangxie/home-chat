/// Constants and build-time defaults matching ray-images serve/chat.
class AppConstants {
  AppConstants._();

  static const String appVersion = '0.1.0';

  static const String defaultSystemPrompt =
      'You are a friendly voice assistant in a spoken conversation. '
      'Reply in the language the user speaks. '
      'Keep answers brief, one to three short sentences, unless asked for more detail. '
      'Your words are read aloud, so use plain spoken sentences only: '
      'no markdown, lists, headings, code, emoji, or URLs. '
      'Write numbers, units, and symbols the way they are said.';

  static const String languageRule =
      "Reply in the language of the user's latest message, whatever language earlier turns used.";

  static const String summaryHeading = 'Summary of the earlier conversation:';

  static const String summaryRequest =
      'Summarize our conversation so far, with the summary of its earlier part if there is one, '
      'as notes for yourself, to carry it on later without it: what I told you about myself, '
      'what we talked about and settled, and anything I asked you to remember or you promised. '
      'Write plain sentences in the language we mostly used, only the notes, as long as they need to be.';

  static const int summaryMaxTokens = 1024;
  static const int keepMessages = 4;
  static const int bytesPerToken = 3;

  static const int defaultLlmMaxTokens = 512;
  static const int defaultContextTokens = 16384;

  static const int sttSampleRate = 16000;
  static const int ttsSampleRate = 24000;
  static const double minPushToTalkSeconds = 0.3;

  static const Duration backendTimeout = Duration(seconds: 120);
  static const Duration connectTimeout = Duration(seconds: 10);
  static const Duration ttsBusyWait = Duration(seconds: 20);
  static const Duration ttsBusyPollInterval = Duration(milliseconds: 300);
  static const Duration llmRetryDelay = Duration(seconds: 1);

  // Build-time defaults supplied via --dart-define.
  static const String defaultSttUrl = String.fromEnvironment(
    'STT_URL',
    defaultValue: 'http://localhost:5005/v1',
  );
  static const String defaultSttModel = String.fromEnvironment(
    'STT_MODEL',
    defaultValue: 'whisper',
  );
  static const String defaultLlmUrl = String.fromEnvironment(
    'LLM_URL',
    defaultValue: 'http://localhost:8080/v1',
  );
  static const String defaultLlmModel = String.fromEnvironment(
    'LLM_MODEL',
    defaultValue: 'qwen3.5-9b-q8-uncensored',
  );
  static const String defaultTtsUrl = String.fromEnvironment(
    'TTS_URL',
    defaultValue: 'http://localhost:5004/v1',
  );
  static const String defaultTtsModel = String.fromEnvironment(
    'TTS_MODEL',
    defaultValue: 'tts',
  );
  static const String defaultVoice = String.fromEnvironment(
    'VOICE',
    defaultValue: '',
  );
  static const String defaultSttToken = String.fromEnvironment(
    'STT_TOKEN',
    defaultValue: '',
  );
  static const String defaultLlmToken = String.fromEnvironment(
    'LLM_TOKEN',
    defaultValue: '',
  );
  static const String defaultTtsToken = String.fromEnvironment(
    'TTS_TOKEN',
    defaultValue: '',
  );
}
