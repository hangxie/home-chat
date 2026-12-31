import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../audio/audio_recorder_service.dart';
import '../core/constants.dart';
import '../core/wav_encoder.dart';
import '../l10n/app_localizations.dart';
import '../services/settings_store.dart';
import '../state/chat_controller.dart';

/// Settings screen covering UI Language, Voice / Voice Reference, System Prompt,
/// Memory, and direct STT / LLM / TTS backend endpoints & secure tokens.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller});

  final ChatController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _sttUrlCtrl;
  late final TextEditingController _sttModelCtrl;
  late final TextEditingController _sttTokenCtrl;

  late final TextEditingController _llmUrlCtrl;
  late final TextEditingController _llmModelCtrl;
  late final TextEditingController _llmTokenCtrl;
  late final TextEditingController _llmMaxTokensCtrl;
  late final TextEditingController _contextTokensCtrl;

  late final TextEditingController _ttsUrlCtrl;
  late final TextEditingController _ttsModelCtrl;
  late final TextEditingController _ttsTokenCtrl;

  late final TextEditingController _systemPromptCtrl;
  late final TextEditingController _refAudioUrlCtrl;
  late final TextEditingController _refTextCtrl;
  late final TextEditingController _ttsInstructionsCtrl;
  late final TextEditingController _ttsSeedCtrl;

  late UiLanguage _uiLanguage;
  late VoiceMode _voiceMode;
  late String _selectedVoice;
  late String _refAudioPath;
  late bool _xVectorOnlyMode;
  late String _ttsTaskType;
  late double _ttsSpeed;
  late bool _handsFreeBargeIn;
  late double _handsFreeHangoverSeconds;

  bool _showSttToken = false;
  bool _showLlmToken = false;
  bool _showTtsToken = false;

  String? _sttTestStatus;
  String? _llmTestStatus;
  String? _ttsTestStatus;
  bool _testingStt = false;
  bool _testingLlm = false;
  bool _testingTts = false;

  // Voice reference clip recorder state
  AudioCapture? _refRecorder;
  StreamSubscription<Uint8List>? _refMicSub;
  final List<Uint8List> _refPcmChunks = [];
  Timer? _refTimer;
  bool _recordingRef = false;
  double _recordingRefSec = 0;
  bool _transcribingRef = false;
  String? _refStatusMessage;

  ChatController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    final s = _controller.settings;
    _sttUrlCtrl = TextEditingController(text: s.sttUrl);
    _sttModelCtrl = TextEditingController(text: s.sttModel);
    _sttTokenCtrl = TextEditingController(text: s.sttToken);

    _llmUrlCtrl = TextEditingController(text: s.llmUrl);
    _llmModelCtrl = TextEditingController(text: s.llmModel);
    _llmTokenCtrl = TextEditingController(text: s.llmToken);
    _llmMaxTokensCtrl = TextEditingController(text: s.llmMaxTokens.toString());
    _contextTokensCtrl = TextEditingController(
      text: s.contextTokens.toString(),
    );

    _ttsUrlCtrl = TextEditingController(text: s.ttsUrl);
    _ttsModelCtrl = TextEditingController(text: s.ttsModel);
    _ttsTokenCtrl = TextEditingController(text: s.ttsToken);

    _systemPromptCtrl = TextEditingController(text: s.systemPrompt);
    _refAudioUrlCtrl = TextEditingController(text: s.refAudioUrl);
    _refTextCtrl = TextEditingController(text: s.refText);
    _ttsInstructionsCtrl = TextEditingController(text: s.ttsInstructions);
    _ttsSeedCtrl = TextEditingController(text: s.ttsSeed?.toString() ?? '');

    _uiLanguage = s.uiLanguage;
    _voiceMode = s.voiceMode;
    _selectedVoice = s.selectedVoice;
    _refAudioPath = s.refAudioPath;
    _xVectorOnlyMode = s.xVectorOnlyMode;
    _ttsTaskType = s.ttsTaskType;
    _ttsSpeed = s.ttsSpeed.clamp(0.25, 4.0);
    _handsFreeBargeIn = s.handsFreeBargeIn;
    _handsFreeHangoverSeconds = s.handsFreeHangoverSeconds.clamp(0.5, 4.0);
  }

  @override
  void dispose() {
    _refTimer?.cancel();
    unawaited(_stopRefRecorder(saveClip: false));
    unawaited(_refRecorder?.dispose());

    _sttUrlCtrl.dispose();
    _sttModelCtrl.dispose();
    _sttTokenCtrl.dispose();
    _llmUrlCtrl.dispose();
    _llmModelCtrl.dispose();
    _llmTokenCtrl.dispose();
    _llmMaxTokensCtrl.dispose();
    _contextTokensCtrl.dispose();
    _ttsUrlCtrl.dispose();
    _ttsModelCtrl.dispose();
    _ttsTokenCtrl.dispose();
    _systemPromptCtrl.dispose();
    _refAudioUrlCtrl.dispose();
    _refTextCtrl.dispose();
    _ttsInstructionsCtrl.dispose();
    _ttsSeedCtrl.dispose();
    super.dispose();
  }

  AppSettings _buildDraftSettings() {
    final maxTokens =
        int.tryParse(_llmMaxTokensCtrl.text.trim()) ??
        AppConstants.defaultLlmMaxTokens;
    final contextTokens =
        int.tryParse(_contextTokensCtrl.text.trim()) ??
        AppConstants.defaultContextTokens;
    final seedText = _ttsSeedCtrl.text.trim();
    final seed = seedText.isEmpty ? null : int.tryParse(seedText);

    return AppSettings(
      sttUrl: _sttUrlCtrl.text.trim(),
      sttModel: _sttModelCtrl.text.trim(),
      sttToken: _sttTokenCtrl.text.trim(),
      llmUrl: _llmUrlCtrl.text.trim(),
      llmModel: _llmModelCtrl.text.trim(),
      llmToken: _llmTokenCtrl.text.trim(),
      llmMaxTokens: maxTokens.clamp(16, 32768),
      contextTokens: contextTokens.clamp(512, 1048576),
      ttsUrl: _ttsUrlCtrl.text.trim(),
      ttsModel: _ttsModelCtrl.text.trim(),
      ttsToken: _ttsTokenCtrl.text.trim(),
      voiceMode: _voiceMode,
      selectedVoice: _selectedVoice,
      refAudioPath: _refAudioPath,
      refAudioUrl: _refAudioUrlCtrl.text.trim(),
      refText: _refTextCtrl.text,
      xVectorOnlyMode: _xVectorOnlyMode,
      ttsTaskType: _ttsTaskType,
      ttsSpeed: _ttsSpeed,
      ttsInstructions: _ttsInstructionsCtrl.text,
      ttsSeed: seed,
      systemPrompt: _systemPromptCtrl.text,
      handsFreeBargeIn: _handsFreeBargeIn,
      handsFreeHangoverSeconds: _handsFreeHangoverSeconds,
      uiLanguage: _uiLanguage,
    );
  }

  Future<void> _save({bool pop = true}) async {
    final l10n = AppLocalizations.of(context);
    final draft = _buildDraftSettings();
    await _controller.updateSettings(draft);
    if (!mounted) return;
    if (pop) {
      Navigator.of(context).pop();
    } else {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l10n.settingsSaved)));
    }
  }

  Future<void> _testService(String name) async {
    final l10n = AppLocalizations.of(context);
    final draft = _buildDraftSettings();
    setState(() {
      if (name == 'STT') {
        _testingStt = true;
        _sttTestStatus = null;
      } else if (name == 'LLM') {
        _testingLlm = true;
        _llmTestStatus = null;
      } else {
        _testingTts = true;
        _ttsTestStatus = null;
      }
    });

    String result;
    try {
      if (name == 'STT') {
        result = await _controller.testSttConnection(draft);
      } else if (name == 'LLM') {
        result = await _controller.testLlmConnection(draft);
        await _controller.updateSettings(draft);
        await _controller.refreshLlmModels(silent: true);
        if (mounted && _controller.settings.llmModel.isNotEmpty) {
          _llmModelCtrl.text = _controller.settings.llmModel;
        }
      } else {
        result = await _controller.testTtsConnection(draft);
        await _controller.updateSettings(draft);
        await _controller.refreshVoices(silent: true);
        if (mounted && _controller.settings.selectedVoice.isNotEmpty) {
          _selectedVoice = _controller.settings.selectedVoice;
        }
      }
    } catch (e) {
      result = l10n.testFailed(e);
    }

    if (!mounted) return;
    setState(() {
      if (name == 'STT') {
        _testingStt = false;
        _sttTestStatus = result;
      } else if (name == 'LLM') {
        _testingLlm = false;
        _llmTestStatus = result;
      } else {
        _testingTts = false;
        _ttsTestStatus = result;
      }
    });
  }

  Future<void> _toggleRecordReference() async {
    final l10n = AppLocalizations.of(context);
    if (_recordingRef) {
      await _stopRefRecorder(saveClip: true);
      return;
    }

    await _controller.suspendMicrophone();
    _refRecorder ??= RecordAudioCapture();
    final permitted = await _refRecorder!.hasPermission();
    if (!permitted) {
      if (!mounted) return;
      setState(() => _refStatusMessage = l10n.micPermissionDenied);
      return;
    }

    try {
      final stream = await _refRecorder!.startPcmStream(
        sampleRate: AppConstants.sttSampleRate,
      );
      _refPcmChunks.clear();
      _refMicSub = stream.listen(_refPcmChunks.add);
      setState(() {
        _recordingRef = true;
        _recordingRefSec = 0;
        _refStatusMessage = l10n.recordingRefHint;
      });
      _refTimer?.cancel();
      _refTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
        if (!mounted || !_recordingRef) return;
        setState(() => _recordingRefSec += 0.1);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _refStatusMessage = l10n.recordingFailed(e));
    }
  }

  Future<void> _stopRefRecorder({required bool saveClip}) async {
    _refTimer?.cancel();
    _refTimer = null;
    await _refMicSub?.cancel();
    _refMicSub = null;
    try {
      await _refRecorder?.stop();
    } catch (_) {
      // Ignore stop error if not running.
    }

    final chunks = List<Uint8List>.of(_refPcmChunks);
    _refPcmChunks.clear();

    if (!saveClip) {
      _recordingRef = false;
      return;
    }

    if (chunks.isEmpty) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        setState(() {
          _recordingRef = false;
          _refStatusMessage = l10n.noAudioCaptured;
        });
      }
      return;
    }

    final wavBytes = encodeWavPcm16(
      chunks,
      sampleRate: AppConstants.sttSampleRate,
    );
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/voice_reference.wav');
    await file.writeAsBytes(wavBytes, flush: true);

    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _recordingRef = false;
      _refAudioPath = file.path;
      _refStatusMessage = l10n.savedRefClip((wavBytes.length / 1024).round());
    });
  }

  Future<void> _pickReferenceFile() async {
    final picked = await FilePicker.pickFile(type: FileType.audio);
    if (picked == null) return;

    final dir = await getApplicationDocumentsDirectory();
    final ext = picked.extension?.isNotEmpty == true
        ? picked.extension!
        : 'wav';
    final dest = File('${dir.path}/voice_reference.$ext');

    final bytes = await picked.readAsBytes();
    await dest.writeAsBytes(bytes, flush: true);

    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      _refAudioPath = dest.path;
      _refStatusMessage = l10n.selectedFile(picked.name);
    });
  }

  Future<void> _transcribeReferenceClip() async {
    final l10n = AppLocalizations.of(context);
    if (_refAudioPath.trim().isEmpty) return;
    final file = File(_refAudioPath);
    if (!await file.exists()) {
      setState(() => _refStatusMessage = l10n.refFileNotFound);
      return;
    }

    setState(() {
      _transcribingRef = true;
      _refStatusMessage = l10n.transcribingRef;
    });

    try {
      await _controller.updateSettings(_buildDraftSettings());
      final bytes = await file.readAsBytes();
      final name = file.path.split(Platform.pathSeparator).last;
      final text = await _controller.transcribeClip(
        bytes,
        filename: name,
        contentType: name.toLowerCase().endsWith('.wav')
            ? 'audio/wav'
            : 'audio/mpeg',
      );
      if (!mounted) return;
      final updatedL10n = AppLocalizations.of(context);
      setState(() {
        _refTextCtrl.text = text;
        _refStatusMessage = text.isEmpty
            ? updatedL10n.sttReturnedEmpty
            : updatedL10n.refTranscriptPopulated;
      });
    } catch (e) {
      if (!mounted) return;
      final updatedL10n = AppLocalizations.of(context);
      setState(() => _refStatusMessage = updatedL10n.sttFailed(e));
    } finally {
      if (mounted) setState(() => _transcribingRef = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.settings),
        actions: [
          FilledButton(
            key: const Key('save_settings_button'),
            onPressed: _save,
            child: Text(l10n.save),
          ),
          const SizedBox(width: 12),
        ],
      ),
      body: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final voices = _controller.voices;
          final effectiveDropdownValue = voices.contains(_selectedVoice)
              ? _selectedVoice
              : (voices.isNotEmpty ? voices.first : null);

          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              // 0. UI Language
              Text(l10n.languageSection, style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              SegmentedButton<UiLanguage>(
                key: const Key('ui_language_selector'),
                segments: [
                  ButtonSegment(
                    value: UiLanguage.system,
                    label: Text(l10n.languageSystem),
                  ),
                  ButtonSegment(
                    value: UiLanguage.en,
                    label: Text(l10n.languageEnglish),
                  ),
                  ButtonSegment(
                    value: UiLanguage.zh,
                    label: Text(l10n.languageChinese),
                  ),
                ],
                selected: {_uiLanguage},
                onSelectionChanged: (selection) async {
                  final next = selection.first;
                  setState(() => _uiLanguage = next);
                  // Apply immediately so the UI updates live.
                  await _controller.updateSettings(
                    _controller.settings.copyWith(uiLanguage: next),
                  );
                },
              ),

              const Divider(height: 28),

              // 1. Voice & Speech
              Text(
                l10n.voiceAndSpeechSection,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              SegmentedButton<VoiceMode>(
                key: const Key('voice_mode_selector'),
                segments: [
                  ButtonSegment(
                    value: VoiceMode.serverVoice,
                    label: Text(l10n.serverVoice),
                    icon: const Icon(Icons.graphic_eq),
                  ),
                  ButtonSegment(
                    value: VoiceMode.voiceReference,
                    label: Text(l10n.voiceReference),
                    icon: const Icon(Icons.record_voice_over),
                  ),
                ],
                selected: {_voiceMode},
                onSelectionChanged: (selection) {
                  setState(() => _voiceMode = selection.first);
                },
              ),
              const SizedBox(height: 12),
              if (_voiceMode == VoiceMode.serverVoice) ...[
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        key: const Key('voice_dropdown'),
                        initialValue: effectiveDropdownValue,
                        decoration: InputDecoration(
                          labelText: l10n.serverVoiceLabel,
                          border: const OutlineInputBorder(),
                        ),
                        items: [
                          for (final voice in voices)
                            DropdownMenuItem(value: voice, child: Text(voice)),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            setState(() => _selectedVoice = value);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      tooltip: l10n.refreshVoices,
                      onPressed: _controller.loadingVoices
                          ? null
                          : () async {
                              await _controller.updateSettings(
                                _buildDraftSettings(),
                              );
                              await _controller.refreshVoices();
                              if (mounted &&
                                  _controller
                                      .settings
                                      .selectedVoice
                                      .isNotEmpty) {
                                setState(
                                  () => _selectedVoice =
                                      _controller.settings.selectedVoice,
                                );
                              }
                            },
                      icon: _controller.loadingVoices
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh),
                    ),
                  ],
                ),
                if (_controller.voicesError != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    _controller.voicesError!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.error,
                    ),
                  ),
                ],
              ] else ...[
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          _refAudioPath.isNotEmpty
                              ? l10n.localClipLabel(
                                  _refAudioPath
                                      .split(Platform.pathSeparator)
                                      .last,
                                )
                              : l10n.noLocalClipSelected,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            FilledButton.tonalIcon(
                              key: const Key('record_ref_button'),
                              onPressed: _toggleRecordReference,
                              icon: Icon(
                                _recordingRef ? Icons.stop : Icons.mic,
                              ),
                              label: Text(
                                _recordingRef
                                    ? l10n.stopRecordingWithSeconds(
                                        _recordingRefSec,
                                      )
                                    : l10n.recordClip,
                              ),
                            ),
                            OutlinedButton.icon(
                              key: const Key('pick_ref_button'),
                              onPressed: _recordingRef
                                  ? null
                                  : _pickReferenceFile,
                              icon: const Icon(Icons.audio_file_outlined),
                              label: Text(l10n.pickAudioFile),
                            ),
                            if (_refAudioPath.isNotEmpty)
                              TextButton.icon(
                                onPressed: () => setState(() {
                                  _refAudioPath = '';
                                  _refStatusMessage = l10n.clearedLocalClip;
                                }),
                                icon: const Icon(Icons.clear, size: 18),
                                label: Text(l10n.clear),
                              ),
                          ],
                        ),
                        if (_refStatusMessage != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            _refStatusMessage!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        TextField(
                          controller: _refAudioUrlCtrl,
                          decoration: InputDecoration(
                            labelText: l10n.refAudioUrlLabel,
                            hintText: l10n.refAudioUrlHint,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          key: const Key('ref_text_input'),
                          controller: _refTextCtrl,
                          maxLines: 3,
                          decoration: InputDecoration(
                            labelText: l10n.refTextLabel,
                            hintText: l10n.refTextHint,
                            border: const OutlineInputBorder(),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: OutlinedButton.icon(
                            onPressed:
                                (_refAudioPath.isEmpty || _transcribingRef)
                                ? null
                                : _transcribeReferenceClip,
                            icon: _transcribingRef
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.transcribe, size: 18),
                            label: Text(l10n.transcribeWithStt),
                          ),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(l10n.xVectorOnlyTitle),
                          subtitle: Text(l10n.xVectorOnlySubtitle),
                          value: _xVectorOnlyMode,
                          onChanged: (v) =>
                              setState(() => _xVectorOnlyMode = v),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.handsFreeBargeInTitle),
                subtitle: Text(l10n.handsFreeBargeInSubtitle),
                value: _handsFreeBargeIn,
                onChanged: (v) => setState(() => _handsFreeBargeIn = v),
              ),
              Row(
                children: [
                  Text(l10n.silencePauseLabel(_handsFreeHangoverSeconds)),
                  Expanded(
                    child: Slider(
                      min: 0.5,
                      max: 4.0,
                      divisions: 35,
                      value: _handsFreeHangoverSeconds.clamp(0.5, 4.0),
                      onChanged: (v) =>
                          setState(() => _handsFreeHangoverSeconds = v),
                    ),
                  ),
                ],
              ),
              Text(
                l10n.silencePauseHelper,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text(l10n.advancedTtsOptions),
                children: [
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    initialValue: _ttsTaskType,
                    decoration: const InputDecoration(
                      labelText: 'task_type',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: const [
                      DropdownMenuItem(value: 'Base', child: Text('Base')),
                      DropdownMenuItem(
                        value: 'CustomVoice',
                        child: Text('CustomVoice'),
                      ),
                      DropdownMenuItem(
                        value: 'VoiceDesign',
                        child: Text('VoiceDesign'),
                      ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _ttsTaskType = v);
                    },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(l10n.speedLabel(_ttsSpeed)),
                      Expanded(
                        child: Slider(
                          min: 0.25,
                          max: 2.0,
                          divisions: 35,
                          value: _ttsSpeed.clamp(0.25, 2.0),
                          onChanged: (v) => setState(() => _ttsSpeed = v),
                        ),
                      ),
                      if ((_ttsSpeed - 1.0).abs() > 0.01)
                        TextButton(
                          onPressed: () => setState(() => _ttsSpeed = 1.0),
                          child: const Text('1.0×'),
                        ),
                    ],
                  ),
                  TextField(
                    controller: _ttsInstructionsCtrl,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: l10n.voiceInstructionsLabel,
                      hintText: l10n.voiceInstructionsHint,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _ttsSeedCtrl,
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: l10n.seedLabel,
                      hintText: l10n.seedHint,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),

              const Divider(height: 28),

              // 2. System Prompt & Memory
              Text(
                l10n.systemPromptAndMemorySection,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('system_prompt_input'),
                controller: _systemPromptCtrl,
                maxLines: 4,
                decoration: InputDecoration(
                  labelText: l10n.systemPromptLabel,
                  hintText: l10n.systemPromptHint,
                  helperText: l10n.systemPromptHelper,
                  helperMaxLines: 3,
                  border: const OutlineInputBorder(),
                ),
              ),
              if (_systemPromptCtrl.text.isNotEmpty)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: () => setState(() => _systemPromptCtrl.clear()),
                    child: Text(l10n.resetToDefault),
                  ),
                ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _llmMaxTokensCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: l10n.llmMaxTokensLabel,
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: _contextTokensCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: l10n.compactionTokensLabel,
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              if (_controller.summary.isNotEmpty) ...[
                const SizedBox(height: 8),
                ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  title: Text(l10n.currentSummaryTitle),
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SelectableText(
                        _controller.summary,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ],

              const Divider(height: 28),

              // 3. Backend Services
              Text(
                l10n.backendServicesSection,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                l10n.backendServicesHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              _BackendCard(
                title: l10n.sttCardTitle,
                urlKey: const Key('stt_url_input'),
                urlController: _sttUrlCtrl,
                modelController: _sttModelCtrl,
                tokenController: _sttTokenCtrl,
                showToken: _showSttToken,
                onToggleToken: () =>
                    setState(() => _showSttToken = !_showSttToken),
                testing: _testingStt,
                testStatus: _sttTestStatus,
                onTest: () => _testService('STT'),
              ),
              const SizedBox(height: 12),
              _BackendCard(
                title: l10n.llmCardTitle,
                urlKey: const Key('llm_url_input'),
                urlController: _llmUrlCtrl,
                modelController: _llmModelCtrl,
                tokenController: _llmTokenCtrl,
                showToken: _showLlmToken,
                onToggleToken: () =>
                    setState(() => _showLlmToken = !_showLlmToken),
                testing: _testingLlm,
                testStatus: _llmTestStatus,
                onTest: () => _testService('LLM'),
                availableModels: _controller.llmModels,
                loadingModels: _controller.loadingLlmModels,
                modelsError: _controller.llmModelsError,
                onRefreshModels: () async {
                  await _controller.updateSettings(_buildDraftSettings());
                  await _controller.refreshLlmModels(silent: true);
                  if (mounted && _controller.settings.llmModel.isNotEmpty) {
                    setState(
                      () => _llmModelCtrl.text = _controller.settings.llmModel,
                    );
                  }
                },
                onSelectModel: (model) =>
                    setState(() => _llmModelCtrl.text = model),
              ),
              const SizedBox(height: 12),
              _BackendCard(
                title: l10n.ttsCardTitle,
                urlKey: const Key('tts_url_input'),
                urlController: _ttsUrlCtrl,
                modelController: _ttsModelCtrl,
                tokenController: _ttsTokenCtrl,
                showToken: _showTtsToken,
                onToggleToken: () =>
                    setState(() => _showTtsToken = !_showTtsToken),
                testing: _testingTts,
                testStatus: _ttsTestStatus,
                onTest: () => _testService('TTS'),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _BackendCard extends StatelessWidget {
  const _BackendCard({
    required this.title,
    required this.urlKey,
    required this.urlController,
    required this.modelController,
    required this.tokenController,
    required this.showToken,
    required this.onToggleToken,
    required this.testing,
    required this.testStatus,
    required this.onTest,
    this.availableModels = const [],
    this.loadingModels = false,
    this.modelsError,
    this.onRefreshModels,
    this.onSelectModel,
  });

  final String title;
  final Key urlKey;
  final TextEditingController urlController;
  final TextEditingController modelController;
  final TextEditingController tokenController;
  final bool showToken;
  final VoidCallback onToggleToken;
  final bool testing;
  final String? testStatus;
  final VoidCallback onTest;
  final List<String> availableModels;
  final bool loadingModels;
  final String? modelsError;
  final VoidCallback? onRefreshModels;
  final ValueChanged<String>? onSelectModel;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isError =
        (testStatus?.startsWith('Failed') ?? false) ||
        (testStatus?.startsWith('连接失败') ?? false);
    final currentModel = modelController.text.trim();
    final dropdownItems = <String>[
      ...availableModels,
      if (currentModel.isNotEmpty && !availableModels.contains(currentModel))
        currentModel,
    ];

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: testing ? null : onTest,
                  child: testing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l10n.test),
                ),
              ],
            ),
            TextField(
              key: urlKey,
              controller: urlController,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: l10n.baseUrlLabel,
                hintText: 'https://host/v1',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: availableModels.isNotEmpty && onSelectModel != null
                      ? DropdownButtonFormField<String>(
                          key: ValueKey('models_${dropdownItems.join(',')}'),
                          initialValue: currentModel.isNotEmpty
                              ? currentModel
                              : dropdownItems.first,
                          isExpanded: true,
                          decoration: InputDecoration(
                            labelText: l10n.modelLabel,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          items: [
                            for (final model in dropdownItems)
                              DropdownMenuItem(
                                value: model,
                                child: Text(
                                  model,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: (value) {
                            if (value != null) onSelectModel!(value);
                          },
                        )
                      : TextField(
                          controller: modelController,
                          autocorrect: false,
                          decoration: InputDecoration(
                            labelText: l10n.modelLabel,
                            hintText: onRefreshModels != null
                                ? l10n.modelAutoHint
                                : null,
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                ),
                if (onRefreshModels != null) ...[
                  const SizedBox(width: 8),
                  IconButton.filledTonal(
                    tooltip: l10n.fetchModelsTooltip,
                    onPressed: loadingModels ? null : onRefreshModels,
                    icon: loadingModels
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                  ),
                ],
              ],
            ),
            if (modelsError != null && testStatus == null) ...[
              const SizedBox(height: 6),
              Text(
                modelsError!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: tokenController,
              obscureText: !showToken,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: l10n.bearerTokenLabel,
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: IconButton(
                  icon: Icon(
                    showToken ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: onToggleToken,
                ),
              ),
            ),
            if (testStatus != null) ...[
              const SizedBox(height: 8),
              Text(
                testStatus!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: isError
                      ? theme.colorScheme.error
                      : const Color(0xFF16A34A),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
