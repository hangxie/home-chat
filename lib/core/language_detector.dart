import 'constants.dart';

/// Supported TTS language names in vLLM-Omni Qwen3-TTS.
const Set<String> ttsLanguages = {
  'english',
  'chinese',
  'japanese',
  'korean',
  'german',
  'french',
  'russian',
  'portuguese',
  'spanish',
  'italian',
};

/// Language codes and English aliases from OpenAI Whisper tokenizer (`speech_languages.py`).
const Map<String, String> whisperLanguages = {
  'en': 'english',
  'zh': 'chinese',
  'de': 'german',
  'es': 'spanish',
  'ru': 'russian',
  'ko': 'korean',
  'fr': 'french',
  'ja': 'japanese',
  'pt': 'portuguese',
  'tr': 'turkish',
  'pl': 'polish',
  'ca': 'catalan',
  'nl': 'dutch',
  'ar': 'arabic',
  'sv': 'swedish',
  'it': 'italian',
  'id': 'indonesian',
  'hi': 'hindi',
  'fi': 'finnish',
  'vi': 'vietnamese',
  'he': 'hebrew',
  'uk': 'ukrainian',
  'el': 'greek',
  'ms': 'malay',
  'cs': 'czech',
  'ro': 'romanian',
  'da': 'danish',
  'hu': 'hungarian',
  'ta': 'tamil',
  'no': 'norwegian',
  'th': 'thai',
  'ur': 'urdu',
  'hr': 'croatian',
  'bg': 'bulgarian',
  'lt': 'lithuanian',
  'la': 'latin',
  'mi': 'maori',
  'ml': 'malayalam',
  'cy': 'welsh',
  'sk': 'slovak',
  'te': 'telugu',
  'fa': 'persian',
  'lv': 'latvian',
  'bn': 'bengali',
  'sr': 'serbian',
  'az': 'azerbaijani',
  'sl': 'slovenian',
  'kn': 'kannada',
  'et': 'estonian',
  'mk': 'macedonian',
  'br': 'breton',
  'eu': 'basque',
  'is': 'icelandic',
  'hy': 'armenian',
  'ne': 'nepali',
  'mn': 'mongolian',
  'bs': 'bosnian',
  'kk': 'kazakh',
  'sq': 'albanian',
  'sw': 'swahili',
  'gl': 'galician',
  'mr': 'marathi',
  'pa': 'punjabi',
  'si': 'sinhala',
  'km': 'khmer',
  'sn': 'shona',
  'yo': 'yoruba',
  'so': 'somali',
  'af': 'afrikaans',
  'oc': 'occitan',
  'ka': 'georgian',
  'be': 'belarusian',
  'tg': 'tajik',
  'sd': 'sindhi',
  'gu': 'gujarati',
  'am': 'amharic',
  'yi': 'yiddish',
  'lo': 'lao',
  'uz': 'uzbek',
  'fo': 'faroese',
  'ht': 'haitian creole',
  'ps': 'pashto',
  'tk': 'turkmen',
  'nn': 'nynorsk',
  'mt': 'maltese',
  'sa': 'sanskrit',
  'lb': 'luxembourgish',
  'my': 'myanmar',
  'bo': 'tibetan',
  'tl': 'tagalog',
  'mg': 'malagasy',
  'as': 'assamese',
  'tt': 'tatar',
  'haw': 'hawaiian',
  'ln': 'lingala',
  'ha': 'hausa',
  'ba': 'bashkir',
  'jw': 'javanese',
  'su': 'sundanese',
  'yue': 'cantonese',
};

final RegExp _japaneseKana = RegExp(r'[\u3040-\u30FF]');
final RegExp _koreanHangul = RegExp(r'[\uAC00-\uD7AF]');
final RegExp _chineseHan = RegExp(r'[\u4E00-\u9FFF]');

/// Determine the language to answer in from unambiguous script, else STT-detected language.
String? replyLanguage(String text, {String? detected}) {
  if (_japaneseKana.hasMatch(text)) return 'japanese';
  if (_koreanHangul.hasMatch(text)) return 'korean';
  if (_chineseHan.hasMatch(text)) return 'chinese';
  if (detected == null || detected.isEmpty) return null;
  final normalized = detected.trim().toLowerCase();
  return whisperLanguages[normalized] ?? normalized;
}

/// Map reply language to a supported TTS language or `'auto'`.
String ttsLanguageFor(String? replyIn) {
  if (replyIn != null && ttsLanguages.contains(replyIn)) {
    return replyIn;
  }
  return 'auto';
}

/// System prompt kept stable across turns so the LLM prefix cache hits.
String buildSystemMessage(String prompt, String summary) {
  final effectivePrompt = prompt.trim().isEmpty
      ? AppConstants.defaultSystemPrompt
      : prompt.trim();
  final base = '$effectivePrompt\n${AppConstants.languageRule}';
  final trimmedSummary = summary.trim();
  if (trimmedSummary.isEmpty) return base;
  return '$base\n\n${AppConstants.summaryHeading}\n$trimmedSummary';
}

/// User message as sent to the LLM and stored in history, with language suffix.
String buildUserMessage(String text, String? language) {
  if (language == null || language.isEmpty) return text;
  final capitalized =
      language[0].toUpperCase() + language.substring(1).toLowerCase();
  return '$text\n\n(Reply in $capitalized.)';
}
