import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/constants.dart';

/// UI display language preference.
enum UiLanguage {
  /// Follow the operating system's language setting.
  system,

  /// English UI.
  en,

  /// Simplified Chinese UI.
  zh,
}

/// How TTS selects a speaker voice.
enum VoiceMode {
  /// Use a named voice registered on the TTS server (`GET /v1/audio/voices`).
  serverVoice,

  /// Zero-shot voice cloning using `ref_audio` (recorded/picked file or URL) + `ref_text`.
  voiceReference,
}

/// Persisted application configuration for direct STT, LLM, and TTS backends.
class AppSettings {
  const AppSettings({
    this.sttUrl = AppConstants.defaultSttUrl,
    this.sttModel = AppConstants.defaultSttModel,
    this.sttToken = AppConstants.defaultSttToken,
    this.llmUrl = AppConstants.defaultLlmUrl,
    this.llmModel = AppConstants.defaultLlmModel,
    this.llmToken = AppConstants.defaultLlmToken,
    this.llmMaxTokens = AppConstants.defaultLlmMaxTokens,
    this.contextTokens = AppConstants.defaultContextTokens,
    this.ttsUrl = AppConstants.defaultTtsUrl,
    this.ttsModel = AppConstants.defaultTtsModel,
    this.ttsToken = AppConstants.defaultTtsToken,
    this.voiceMode = VoiceMode.serverVoice,
    this.selectedVoice = AppConstants.defaultVoice,
    this.refAudioPath = '',
    this.refAudioUrl = '',
    this.refText = '',
    this.xVectorOnlyMode = false,
    this.ttsTaskType = 'Base',
    this.ttsSpeed = 1.0,
    this.ttsInstructions = '',
    this.ttsSeed,
    this.systemPrompt = '',
    this.handsFreeBargeIn = false,
    this.handsFreeHangoverSeconds = 0.8,
    this.uiLanguage = UiLanguage.system,
  });

  final String sttUrl;
  final String sttModel;
  final String sttToken;

  final String llmUrl;
  final String llmModel;
  final String llmToken;
  final int llmMaxTokens;
  final int contextTokens;

  final String ttsUrl;
  final String ttsModel;
  final String ttsToken;

  final VoiceMode voiceMode;
  final String selectedVoice;
  final String refAudioPath;
  final String refAudioUrl;
  final String refText;
  final bool xVectorOnlyMode;

  final String ttsTaskType;
  final double ttsSpeed;
  final String ttsInstructions;
  final int? ttsSeed;

  final String systemPrompt;
  final bool handsFreeBargeIn;
  final double handsFreeHangoverSeconds;
  final UiLanguage uiLanguage;

  Locale? get resolvedLocale => switch (uiLanguage) {
    UiLanguage.system => null,
    UiLanguage.en => const Locale('en'),
    UiLanguage.zh => const Locale('zh'),
  };

  String get normalizedSttUrl => normalizeBaseUrl(sttUrl);
  String get normalizedLlmUrl => normalizeBaseUrl(llmUrl);
  String get normalizedTtsUrl => normalizeBaseUrl(ttsUrl);

  bool get hasRefAudio =>
      refAudioPath.trim().isNotEmpty || refAudioUrl.trim().isNotEmpty;

  String get voiceSummary {
    if (voiceMode == VoiceMode.voiceReference) {
      if (refAudioPath.trim().isNotEmpty) {
        final name = refAudioPath.split(Platform.pathSeparator).last;
        return 'Ref: $name';
      }
      if (refAudioUrl.trim().isNotEmpty) {
        return 'Ref: URL';
      }
      return 'Ref: unset';
    }
    return selectedVoice.trim().isEmpty ? 'No voice' : selectedVoice.trim();
  }

  /// Resolve `ref_audio` for `POST /v1/audio/speech`: encodes local file as a
  /// `data:<mime>;base64,...` URI, or returns `refAudioUrl`.
  Future<String?> resolveRefAudio() async {
    final path = refAudioPath.trim();
    if (path.isNotEmpty) {
      final file = File(path);
      if (!await file.exists()) {
        throw StateError('Voice reference file not found: $path');
      }
      final bytes = await file.readAsBytes();
      final mime = _mimeTypeForPath(path);
      return 'data:$mime;base64,${base64Encode(bytes)}';
    }
    final url = refAudioUrl.trim();
    if (url.isNotEmpty) return url;
    return null;
  }

  AppSettings copyWith({
    String? sttUrl,
    String? sttModel,
    String? sttToken,
    String? llmUrl,
    String? llmModel,
    String? llmToken,
    int? llmMaxTokens,
    int? contextTokens,
    String? ttsUrl,
    String? ttsModel,
    String? ttsToken,
    VoiceMode? voiceMode,
    String? selectedVoice,
    String? refAudioPath,
    String? refAudioUrl,
    String? refText,
    bool? xVectorOnlyMode,
    String? ttsTaskType,
    double? ttsSpeed,
    String? ttsInstructions,
    int? ttsSeed,
    bool clearTtsSeed = false,
    String? systemPrompt,
    bool? handsFreeBargeIn,
    double? handsFreeHangoverSeconds,
    UiLanguage? uiLanguage,
  }) {
    return AppSettings(
      sttUrl: sttUrl ?? this.sttUrl,
      sttModel: sttModel ?? this.sttModel,
      sttToken: sttToken ?? this.sttToken,
      llmUrl: llmUrl ?? this.llmUrl,
      llmModel: llmModel ?? this.llmModel,
      llmToken: llmToken ?? this.llmToken,
      llmMaxTokens: llmMaxTokens ?? this.llmMaxTokens,
      contextTokens: contextTokens ?? this.contextTokens,
      ttsUrl: ttsUrl ?? this.ttsUrl,
      ttsModel: ttsModel ?? this.ttsModel,
      ttsToken: ttsToken ?? this.ttsToken,
      voiceMode: voiceMode ?? this.voiceMode,
      selectedVoice: selectedVoice ?? this.selectedVoice,
      refAudioPath: refAudioPath ?? this.refAudioPath,
      refAudioUrl: refAudioUrl ?? this.refAudioUrl,
      refText: refText ?? this.refText,
      xVectorOnlyMode: xVectorOnlyMode ?? this.xVectorOnlyMode,
      ttsTaskType: ttsTaskType ?? this.ttsTaskType,
      ttsSpeed: ttsSpeed ?? this.ttsSpeed,
      ttsInstructions: ttsInstructions ?? this.ttsInstructions,
      ttsSeed: clearTtsSeed ? null : (ttsSeed ?? this.ttsSeed),
      systemPrompt: systemPrompt ?? this.systemPrompt,
      handsFreeBargeIn: handsFreeBargeIn ?? this.handsFreeBargeIn,
      handsFreeHangoverSeconds:
          handsFreeHangoverSeconds ?? this.handsFreeHangoverSeconds,
      uiLanguage: uiLanguage ?? this.uiLanguage,
    );
  }

  static String normalizeBaseUrl(String raw) {
    var trimmed = raw.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static String _mimeTypeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.m4a') || lower.endsWith('.mp4')) return 'audio/mp4';
    if (lower.endsWith('.ogg') || lower.endsWith('.opus')) return 'audio/ogg';
    if (lower.endsWith('.flac')) return 'audio/flac';
    if (lower.endsWith('.webm')) return 'audio/webm';
    return 'audio/wav';
  }
}

/// Abstract key-value storage for bearer tokens (real impl uses FlutterSecureStorage).
abstract class TokenStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureTokenStorage implements TokenStorage {
  SecureTokenStorage([FlutterSecureStorage? storage])
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Loads and persists [AppSettings] across SharedPreferences and secure storage.
class SettingsStore {
  SettingsStore({
    required SharedPreferences preferences,
    required TokenStorage tokenStorage,
  }) : _prefs = preferences,
       _tokens = tokenStorage;

  static Future<SettingsStore> create() async {
    final prefs = await SharedPreferences.getInstance();
    return SettingsStore(
      preferences: prefs,
      tokenStorage: SecureTokenStorage(),
    );
  }

  final SharedPreferences _prefs;
  final TokenStorage _tokens;

  static const _kSttUrl = 'stt_url';
  static const _kSttModel = 'stt_model';
  static const _kLlmUrl = 'llm_url';
  static const _kLlmModel = 'llm_model';
  static const _kLlmMaxTokens = 'llm_max_tokens';
  static const _kContextTokens = 'context_tokens';
  static const _kTtsUrl = 'tts_url';
  static const _kTtsModel = 'tts_model';
  static const _kVoiceMode = 'voice_mode';
  static const _kSelectedVoice = 'selected_voice';
  static const _kRefAudioPath = 'ref_audio_path';
  static const _kRefAudioUrl = 'ref_audio_url';
  static const _kRefText = 'ref_text';
  static const _kXVectorOnly = 'x_vector_only_mode';
  static const _kTtsTaskType = 'tts_task_type';
  static const _kTtsSpeed = 'tts_speed';
  static const _kTtsInstructions = 'tts_instructions';
  static const _kTtsSeed = 'tts_seed';
  static const _kSystemPrompt = 'system_prompt';
  static const _kHandsFreeBargeIn = 'hands_free_barge_in';
  static const _kHandsFreeHangoverSeconds = 'hands_free_hangover_seconds';
  static const _kUiLanguage = 'ui_language';

  static const _kSttToken = 'home_chat_stt_token';
  static const _kLlmToken = 'home_chat_llm_token';
  static const _kTtsToken = 'home_chat_tts_token';

  Future<AppSettings> load() async {
    final sttToken =
        await _readTokenSafely(_kSttToken) ?? AppConstants.defaultSttToken;
    final llmToken =
        await _readTokenSafely(_kLlmToken) ?? AppConstants.defaultLlmToken;
    final ttsToken =
        await _readTokenSafely(_kTtsToken) ?? AppConstants.defaultTtsToken;

    final voiceModeName = _prefs.getString(_kVoiceMode);
    final voiceMode = VoiceMode.values.firstWhere(
      (m) => m.name == voiceModeName,
      orElse: () => VoiceMode.serverVoice,
    );
    final uiLanguageName = _prefs.getString(_kUiLanguage);
    final uiLanguage = UiLanguage.values.firstWhere(
      (l) => l.name == uiLanguageName,
      orElse: () => UiLanguage.system,
    );

    return AppSettings(
      sttUrl: _prefs.getString(_kSttUrl) ?? AppConstants.defaultSttUrl,
      sttModel: _prefs.getString(_kSttModel) ?? AppConstants.defaultSttModel,
      sttToken: sttToken,
      llmUrl: _prefs.getString(_kLlmUrl) ?? AppConstants.defaultLlmUrl,
      llmModel: _prefs.getString(_kLlmModel) ?? AppConstants.defaultLlmModel,
      llmToken: llmToken,
      llmMaxTokens:
          _prefs.getInt(_kLlmMaxTokens) ?? AppConstants.defaultLlmMaxTokens,
      contextTokens:
          _prefs.getInt(_kContextTokens) ?? AppConstants.defaultContextTokens,
      ttsUrl: _prefs.getString(_kTtsUrl) ?? AppConstants.defaultTtsUrl,
      ttsModel: _prefs.getString(_kTtsModel) ?? AppConstants.defaultTtsModel,
      ttsToken: ttsToken,
      voiceMode: voiceMode,
      selectedVoice:
          _prefs.getString(_kSelectedVoice) ?? AppConstants.defaultVoice,
      refAudioPath: _prefs.getString(_kRefAudioPath) ?? '',
      refAudioUrl: _prefs.getString(_kRefAudioUrl) ?? '',
      refText: _prefs.getString(_kRefText) ?? '',
      xVectorOnlyMode: _prefs.getBool(_kXVectorOnly) ?? false,
      ttsTaskType: _prefs.getString(_kTtsTaskType) ?? 'Base',
      ttsSpeed: _prefs.getDouble(_kTtsSpeed) ?? 1.0,
      ttsInstructions: _prefs.getString(_kTtsInstructions) ?? '',
      ttsSeed: _prefs.getInt(_kTtsSeed),
      systemPrompt: _prefs.getString(_kSystemPrompt) ?? '',
      handsFreeBargeIn: _prefs.getBool(_kHandsFreeBargeIn) ?? false,
      handsFreeHangoverSeconds:
          (_prefs.getDouble(_kHandsFreeHangoverSeconds) ?? 0.8).clamp(0.5, 4.0),
      uiLanguage: uiLanguage,
    );
  }

  Future<void> save(AppSettings settings) async {
    await Future.wait([
      _prefs.setString(_kSttUrl, settings.sttUrl),
      _prefs.setString(_kSttModel, settings.sttModel),
      _prefs.setString(_kLlmUrl, settings.llmUrl),
      _prefs.setString(_kLlmModel, settings.llmModel),
      _prefs.setInt(_kLlmMaxTokens, settings.llmMaxTokens),
      _prefs.setInt(_kContextTokens, settings.contextTokens),
      _prefs.setString(_kTtsUrl, settings.ttsUrl),
      _prefs.setString(_kTtsModel, settings.ttsModel),
      _prefs.setString(_kVoiceMode, settings.voiceMode.name),
      _prefs.setString(_kSelectedVoice, settings.selectedVoice),
      _prefs.setString(_kRefAudioPath, settings.refAudioPath),
      _prefs.setString(_kRefAudioUrl, settings.refAudioUrl),
      _prefs.setString(_kRefText, settings.refText),
      _prefs.setBool(_kXVectorOnly, settings.xVectorOnlyMode),
      _prefs.setString(_kTtsTaskType, settings.ttsTaskType),
      _prefs.setDouble(_kTtsSpeed, settings.ttsSpeed),
      _prefs.setString(_kTtsInstructions, settings.ttsInstructions),
      if (settings.ttsSeed != null)
        _prefs.setInt(_kTtsSeed, settings.ttsSeed!)
      else
        _prefs.remove(_kTtsSeed),
      _prefs.setString(_kSystemPrompt, settings.systemPrompt),
      _prefs.setBool(_kHandsFreeBargeIn, settings.handsFreeBargeIn),
      _prefs.setDouble(
        _kHandsFreeHangoverSeconds,
        settings.handsFreeHangoverSeconds,
      ),
      _prefs.setString(_kUiLanguage, settings.uiLanguage.name),
      _writeToken(_kSttToken, settings.sttToken),
      _writeToken(_kLlmToken, settings.llmToken),
      _writeToken(_kTtsToken, settings.ttsToken),
    ]);
  }

  Future<String?> _readTokenSafely(String key) async {
    try {
      return await _tokens.read(key);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeToken(String key, String value) async {
    if (value.isEmpty) {
      await _tokens.delete(key);
    } else {
      await _tokens.write(key, value);
    }
  }
}
