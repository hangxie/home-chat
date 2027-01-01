import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Application UI strings in English (`en`) and Simplified Chinese (`zh`).
class AppLocalizations {
  const AppLocalizations(this.locale);

  final Locale locale;

  bool get isZh => locale.languageCode == 'zh';

  static const List<Locale> supportedLocales = [Locale('en'), Locale('zh')];

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  static AppLocalizations of(BuildContext context) {
    final result = Localizations.of<AppLocalizations>(
      context,
      AppLocalizations,
    );
    return result ?? const AppLocalizations(Locale('en'));
  }

  // App / ChatScreen
  String get appTitle => 'HomeChat';
  String get voice => isZh ? '音色' : 'Voice';
  String get voiceReferenceAndSettings =>
      isZh ? '声音参考 / 设置' : 'Voice Reference / Settings';
  String get customVoiceReference =>
      isZh ? '自定义声音参考' : 'Custom Voice Reference';
  String get noServerVoicesLoaded => isZh
      ? '尚未加载服务端音色。请在设置中检查 TTS 地址和令牌，或点击刷新。'
      : 'No server voices loaded. Check TTS URL and Bearer token in Settings, or tap Refresh.';
  String get refreshVoices => isZh ? '刷新音色' : 'Refresh voices';
  String get handsFreeOn => isZh ? '免提：开' : 'Hands-free: on';
  String get handsFreeOff => isZh ? '免提：关' : 'Hands-free: off';
  String get newConversation => isZh ? '新对话' : 'New conversation';
  String get settings => isZh ? '设置' : 'Settings';

  String get emptyHintTitle => isZh
      ? '按住说话、开启免提，或在下方输入文字'
      : 'Hold to talk, enable Hands-free, or type below';
  String emptyHintSubtitle(String voiceSummary, String modelLabel) => isZh
      ? '音色：$voiceSummary · 模型：$modelLabel'
      : 'Voice: $voiceSummary · Model: $modelLabel';
  String get autoModelLabel => isZh ? '自动' : '(auto)';
  String get openSettingsUrlsTokens =>
      isZh ? '打开设置（服务地址与令牌）' : 'Open Settings (URLs & Tokens)';

  String get listeningHandsFree =>
      isZh ? '正在聆听（免提）…' : 'Listening (hands-free)…';
  String get connectingMic => isZh ? '正在连接麦克风…' : 'Connecting mic…';
  String get releaseToSend => isZh ? '松开发送' : 'Release to send';
  String get speakingMicPaused =>
      isZh ? '正在播报（麦克风已暂停，按住可打断）' : 'Speaking (mic paused — hold to interrupt)';
  String get handsFreeActiveSpeak =>
      isZh ? '免提已开启，直接说话即可' : 'Hands-free active — just speak';
  String get holdToTalk => isZh ? '按住说话' : 'Hold to talk';
  String get stopSpeaking => isZh ? '停止播报' : 'Stop speaking';
  String get typeMessageHint => isZh ? '或者输入文字消息' : 'Or type a message';
  String get send => isZh ? '发送' : 'Send';
  String get compacting => isZh ? '正在压缩上下文…' : 'Compacting…';

  String get noVoice => isZh ? '未选择音色' : 'No voice';
  String get refUnset => isZh ? '参考：未设置' : 'Ref: unset';
  String get refUrl => isZh ? '参考：URL' : 'Ref: URL';
  String refFile(String name) => isZh ? '参考：$name' : 'Ref: $name';

  // Translate dynamic status messages emitted by ChatController.
  String translateStatus(String raw) {
    if (!isZh || raw.isEmpty) return raw;
    if (raw == 'Listening…') return '正在聆听…';
    if (raw == 'Thinking…') return '正在思考…';
    if (raw == 'Hands-free paused for phone call') return '通话期间免提已暂停';
    if (raw == 'Hands-free: listening for speech') return '免提：正在等待说话';
    if (raw == 'Too short; hold while speaking.') return '时间太短，请按住按钮说话。';
    if (raw == 'Microphone ready — hold to talk.') return '麦克风已就绪，请按住说话。';
    if (raw == 'Microphone permission denied.') return '麦克风权限被拒绝。';
    if (raw.startsWith('Speaking · chunk ')) {
      final n = raw.substring('Speaking · chunk '.length);
      return '正在播报 · 第 $n 段';
    }
    if (raw.startsWith('Voices unavailable: ')) {
      return '无法获取音色：${raw.substring('Voices unavailable: '.length)}';
    }
    if (raw.startsWith('LLM models unavailable: ')) {
      return '无法获取模型：${raw.substring('LLM models unavailable: '.length)}';
    }
    if (raw.startsWith('Microphone unavailable: ')) {
      return '麦克风不可用：${raw.substring('Microphone unavailable: '.length)}';
    }
    if (raw.startsWith('Microphone error: ')) {
      return '麦克风错误：${raw.substring('Microphone error: '.length)}';
    }
    if (raw.startsWith('Compaction failed: ')) {
      return '上下文压缩失败：${raw.substring('Compaction failed: '.length)}';
    }
    if (raw.startsWith('Error: ')) {
      return '错误：${raw.substring('Error: '.length)}';
    }
    return raw;
  }

  // SettingsScreen
  String get save => isZh ? '保存' : 'Save';
  String get settingsSaved => isZh ? '设置已保存' : 'Settings saved';

  String get languageSection => isZh ? '界面语言' : 'UI Language';
  String get languageSystem => isZh ? '跟随系统' : 'System';
  String get languageEnglish => 'English';
  String get languageChinese => '中文';

  String get voiceAndSpeechSection => isZh ? '语音与播报' : 'Voice & Speech';
  String get serverVoice => isZh ? '服务端音色' : 'Server Voice';
  String get voiceReference => isZh ? '声音参考' : 'Voice Reference';
  String get serverVoiceLabel => isZh ? '服务端音色' : 'Server voice';

  String localClipLabel(String fileName) =>
      isZh ? '本地音频：$fileName' : 'Local clip: $fileName';
  String get noLocalClipSelected =>
      isZh ? '尚未选择本地参考音频' : 'No local reference clip selected';
  String stopRecordingWithSeconds(double sec) => isZh
      ? '停止 (${sec.toStringAsFixed(1)}秒)'
      : 'Stop (${sec.toStringAsFixed(1)}s)';
  String get recordClip => isZh ? '录制参考音频' : 'Record clip';
  String get pickAudioFile => isZh ? '选择音频文件' : 'Pick audio file';
  String get clear => isZh ? '清除' : 'Clear';
  String get clearedLocalClip => isZh ? '已清除本地参考音频。' : 'Cleared local clip.';
  String get recordingRefHint => isZh
      ? '正在录制参考音频（建议 3–10 秒）…'
      : 'Recording reference audio (3–10 s recommended)…';
  String get noAudioCaptured => isZh ? '未录到音频。' : 'No audio captured.';
  String savedRefClip(int kb) =>
      isZh ? '已保存参考音频（$kb kB WAV）。' : 'Saved reference clip ($kb kB WAV).';
  String selectedFile(String name) => isZh ? '已选择 $name。' : 'Selected $name.';
  String get refFileNotFound =>
      isZh ? '未找到参考音频文件。' : 'Reference file not found.';
  String get transcribingRef =>
      isZh ? '正在调用 STT 识别参考音频…' : 'Transcribing reference clip with STT…';
  String get sttReturnedEmpty =>
      isZh ? 'STT 返回内容为空。' : 'STT returned empty transcript.';
  String get refTranscriptPopulated =>
      isZh ? '已自动填充参考文本。' : 'Reference transcript populated.';
  String sttFailed(Object err) =>
      isZh ? 'STT 识别失败：$err' : 'STT transcription failed: $err';
  String recordingFailed(Object err) =>
      isZh ? '录音失败：$err' : 'Recording failed: $err';
  String get micPermissionDenied =>
      isZh ? '麦克风权限被拒绝。' : 'Microphone permission denied.';

  String get refAudioUrlLabel =>
      isZh ? '或输入参考音频 URL / 路径' : 'Or reference audio URL / path';
  String get refAudioUrlHint => isZh
      ? 'https://…（未设置本地音频时生效）'
      : 'https://… (used when no local clip is set)';
  String get refTextLabel =>
      isZh ? '参考音频文本 (ref_text)' : 'Reference transcript (ref_text)';
  String get refTextHint => isZh
      ? '参考音频中所说的准确文字内容'
      : 'Exact words spoken in the reference audio clip';
  String get transcribeWithStt =>
      isZh ? '用 STT 识别参考音频' : 'Transcribe clip with STT';
  String get xVectorOnlyTitle => 'x_vector_only_mode';
  String get xVectorOnlySubtitle => isZh
      ? '仅使用声纹向量（无需填写参考文本）'
      : 'Speaker embedding only (skip reference transcript)';

  String get handsFreeBargeInTitle =>
      isZh ? '免提语音打断' : 'Hands-free voice barge-in';
  String get handsFreeBargeInSubtitle => isZh
      ? '播报时保持麦克风开启以支持语音打断（推荐佩戴耳机或真机硬件回声消除；关闭可防止扬声器自激）'
      : 'Keep mic live while speaking to interrupt by voice (best with headphones; off prevents speaker echo loops)';
  String silencePauseLabel(double seconds) => isZh
      ? '停顿判定：${seconds.toStringAsFixed(1)} 秒'
      : 'Silence pause: ${seconds.toStringAsFixed(1)} s';
  String get silencePauseHelper => isZh
      ? '免提模式下停顿多久后自动发送语音。'
      : 'How long hands-free waits after you pause before sending your speech.';

  String get advancedTtsOptions => isZh ? '高级 TTS 选项' : 'Advanced TTS options';
  String speedLabel(double speed) => isZh
      ? '语速：${speed.toStringAsFixed(2)}×'
      : 'Speed: ${speed.toStringAsFixed(2)}×';
  String get voiceInstructionsLabel =>
      isZh ? '语音风格指令（可选）' : 'Voice instructions (optional)';
  String get voiceInstructionsHint => isZh
      ? '风格或情绪提示（CustomVoice / VoiceDesign）'
      : 'Style or emotion hints (CustomVoice/VoiceDesign)';
  String get seedLabel => isZh ? '随机种子（可选整数）' : 'Seed (optional integer)';
  String get seedHint => isZh ? '留空使用默认采样' : 'Leave blank for default sampling';

  String get systemPromptAndMemorySection =>
      isZh ? '系统提示词与记忆' : 'System Prompt & Memory';
  String get systemPromptLabel => isZh ? '系统提示词' : 'System prompt';
  String get systemPromptHint =>
      isZh ? '留空使用默认语音助手提示词' : 'Leave blank to use the default voice prompt';
  String get systemPromptHelper => isZh
      ? '修改将应用于下一条消息。点击“新对话”可清空历史重新开始。'
      : 'Changes apply to your next message. Choose New conversation to start fresh without earlier messages.';
  String get resetToDefault => isZh ? '恢复默认' : 'Reset to default';
  String get llmMaxTokensLabel => isZh ? 'LLM 最大输出 Token' : 'LLM max tokens';
  String get compactionTokensLabel => isZh ? '压缩阈值 Token' : 'Compaction tokens';
  String get currentSummaryTitle =>
      isZh ? '当前对话摘要' : 'Current conversation summary';

  String get backendServicesSection => isZh ? '后端服务' : 'Backend Services';
  String get backendServicesHint => isZh
      ? '直连 OpenAI 兼容接口（需包含 /v1）。Bearer 令牌保存在设备安全存储中。'
      : 'Direct OpenAI-compatible endpoints (include /v1). Bearer tokens are stored in device secure storage.';
  String get sttCardTitle => isZh ? 'STT（语音转文字）' : 'STT (Speech-to-Text)';
  String get llmCardTitle => isZh ? 'LLM（大语言模型）' : 'LLM (Chat Completions)';
  String get ttsCardTitle => isZh ? 'TTS（文字转语音）' : 'TTS (Text-to-Speech)';
  String get test => isZh ? '测试' : 'Test';
  String get baseUrlLabel => isZh ? '服务地址 (Base URL)' : 'Base URL';
  String get modelLabel => isZh ? '模型' : 'Model';
  String get modelAutoHint =>
      isZh ? '自动从 /models 获取' : 'Auto-detected from /models';
  String get fetchModelsTooltip =>
      isZh ? '从 /models 刷新模型列表' : 'Fetch models from /models';
  String get bearerTokenLabel =>
      isZh ? 'Bearer 令牌（可选）' : 'Bearer token (optional)';
  String testFailed(Object err) => isZh ? '连接失败：$err' : 'Failed: $err';
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) =>
      locale.languageCode == 'en' || locale.languageCode == 'zh';

  @override
  Future<AppLocalizations> load(Locale locale) =>
      SynchronousFuture<AppLocalizations>(AppLocalizations(locale));

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}
