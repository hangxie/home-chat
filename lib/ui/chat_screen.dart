import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/conversation_models.dart';
import '../l10n/app_localizations.dart';
import '../services/settings_store.dart';
import '../state/chat_controller.dart';
import 'settings_screen.dart';

/// Main voice chat screen with functional parity to `chat.html`.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.controller});

  final ChatController controller;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  int _lastLogCount = 0;
  String _lastTailText = '';

  ChatController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    final log = _controller.log;
    final count = log.length;
    final tailText = count > 0 ? log.last.text : '';
    final isNewUserMessage =
        count > _lastLogCount && log.last.role == ChatRole.user;
    final changed = count != _lastLogCount || tailText != _lastTailText;

    _lastLogCount = count;
    _lastTailText = tailText;

    if (changed) {
      _followScroll(always: isNewUserMessage);
    }
  }

  void _followScroll({bool always = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final position = _scrollController.position;
      final nearBottom = position.maxScrollExtent - position.pixels < 64;
      if (always || nearBottom) {
        _scrollController.animateTo(
          position.maxScrollExtent,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _submitText() async {
    final draft = _textController.text;
    if (_controller.isCallActive || draft.trim().isEmpty) return;
    await _controller.sendText(
      draft,
      onAccepted: () {
        if (mounted && _textController.text == draft) _textController.clear();
      },
    );
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsScreen(controller: _controller),
      ),
    );
  }

  String _localizedVoiceSummary(AppSettings settings, AppLocalizations l10n) {
    if (settings.voiceMode == VoiceMode.voiceReference) {
      if (settings.refAudioPath.trim().isNotEmpty) {
        final name = settings.refAudioPath.split(Platform.pathSeparator).last;
        return l10n.refFile(name);
      }
      if (settings.refAudioUrl.trim().isNotEmpty) {
        return l10n.refUrl;
      }
      return l10n.refUnset;
    }
    return settings.selectedVoice.trim().isEmpty
        ? l10n.noVoice
        : settings.selectedVoice.trim();
  }

  Future<void> _showQuickVoicePicker() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        return ListenableBuilder(
          listenable: _controller,
          builder: (context, _) {
            final l10n = AppLocalizations.of(sheetContext);
            final voices = _controller.voices;
            final settings = _controller.settings;
            final theme = Theme.of(sheetContext);

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(l10n.voice, style: theme.textTheme.titleMedium),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: () {
                            Navigator.of(sheetContext).pop();
                            _openSettings();
                          },
                          icon: const Icon(Icons.tune, size: 18),
                          label: Text(l10n.voiceReferenceAndSettings),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    if (settings.hasRefAudio)
                      ListTile(
                        leading: Icon(
                          settings.voiceMode == VoiceMode.voiceReference
                              ? Icons.radio_button_checked
                              : Icons.radio_button_off,
                        ),
                        title: Text(l10n.customVoiceReference),
                        subtitle: Text(
                          settings.refText.trim().isEmpty
                              ? _localizedVoiceSummary(settings, l10n)
                              : settings.refText.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          _controller.updateSettings(
                            settings.copyWith(
                              voiceMode: VoiceMode.voiceReference,
                            ),
                          );
                        },
                      ),
                    if (_controller.voicesError != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          _controller.voicesError!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ),
                    if (voices.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          l10n.noServerVoicesLoaded,
                          style: theme.textTheme.bodySmall,
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 280),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: voices.length,
                          itemBuilder: (context, index) {
                            final voice = voices[index];
                            final selected =
                                settings.voiceMode == VoiceMode.serverVoice &&
                                settings.selectedVoice == voice;
                            return ListTile(
                              leading: Icon(
                                selected
                                    ? Icons.radio_button_checked
                                    : Icons.radio_button_off,
                              ),
                              title: Text(voice),
                              onTap: () {
                                Navigator.of(sheetContext).pop();
                                _controller.updateSettings(
                                  settings.copyWith(
                                    voiceMode: VoiceMode.serverVoice,
                                    selectedVoice: voice,
                                  ),
                                );
                              },
                            );
                          },
                        ),
                      ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: _controller.loadingVoices
                            ? null
                            : _controller.refreshVoices,
                        icon: _controller.loadingVoices
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: Text(l10n.refreshVoices),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final l10n = AppLocalizations.of(context);
        final theme = Theme.of(context);
        final colorScheme = theme.colorScheme;
        final isHandsFree = _controller.isHandsFree;
        final voiceSummary = _localizedVoiceSummary(_controller.settings, l10n);

        return Scaffold(
          appBar: AppBar(
            titleSpacing: 12,
            title: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _showQuickVoicePicker,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.appTitle,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _controller.settings.voiceMode ==
                                  VoiceMode.voiceReference
                              ? Icons.record_voice_over
                              : Icons.graphic_eq,
                          size: 13,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            voiceSummary,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        const Icon(Icons.arrow_drop_down, size: 16),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: TextButton.icon(
                  key: const Key('handsfree_button'),
                  onPressed: _controller.isTalkPressed
                      ? null
                      : _controller.toggleHandsFree,
                  style: TextButton.styleFrom(
                    backgroundColor: isHandsFree
                        ? const Color(0xFF16A34A)
                        : colorScheme.surfaceContainerHighest,
                    foregroundColor: isHandsFree
                        ? Colors.white
                        : colorScheme.onSurface,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  icon: Icon(
                    isHandsFree ? Icons.hearing : Icons.hearing_disabled,
                    size: 18,
                  ),
                  label: Text(
                    isHandsFree ? l10n.handsFreeOn : l10n.handsFreeOff,
                  ),
                ),
              ),
              IconButton(
                key: const Key('new_conversation_button'),
                tooltip: l10n.newConversation,
                onPressed: _controller.newConversation,
                icon: const Icon(Icons.add_comment_outlined),
              ),
              IconButton(
                key: const Key('settings_button'),
                tooltip: l10n.settings,
                onPressed: _openSettings,
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ),
          body: Column(
            children: [
              Expanded(
                child: _controller.log.isEmpty
                    ? _EmptyChatHint(
                        settings: _controller.settings,
                        voiceSummary: voiceSummary,
                        voicesError: _controller.voicesError,
                        onOpenSettings: _openSettings,
                      )
                    : ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                        itemCount: _controller.log.length,
                        itemBuilder: (context, index) {
                          return _ChatBubble(entry: _controller.log[index]);
                        },
                      ),
              ),
              _BottomControlDock(
                controller: _controller,
                textController: _textController,
                onSubmitText: _submitText,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _EmptyChatHint extends StatelessWidget {
  const _EmptyChatHint({
    required this.settings,
    required this.voiceSummary,
    required this.voicesError,
    required this.onOpenSettings,
  });

  final AppSettings settings;
  final String voiceSummary;
  final String? voicesError;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final needsSetup =
        voicesError != null ||
        settings.sttUrl.contains('localhost') ||
        settings.llmUrl.contains('localhost') ||
        settings.ttsUrl.contains('localhost');
    final modelLabel = settings.llmModel.trim().isEmpty
        ? l10n.autoModelLabel
        : settings.llmModel;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.mic_none_rounded,
              size: 48,
              color: colorScheme.primary.withValues(alpha: 0.7),
            ),
            const SizedBox(height: 12),
            Text(
              l10n.emptyHintTitle,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              l10n.emptyHintSubtitle(voiceSummary, modelLabel),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (voicesError != null) ...[
              const SizedBox(height: 12),
              Text(
                voicesError!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.error,
                ),
              ),
            ],
            if (needsSetup) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: onOpenSettings,
                icon: const Icon(Icons.settings_outlined, size: 18),
                label: Text(l10n.openSettingsUrlsTokens),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({required this.entry});

  final ChatLogEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    if (entry.isError) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 16, color: colorScheme.error),
            const SizedBox(width: 6),
            Expanded(
              child: SelectableText(
                entry.text,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.error,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final isUser = entry.role == ChatRole.user;
    final bubbleColor = isUser
        ? colorScheme.primaryContainer
        : colorScheme.surfaceContainerHighest;
    final textColor = isUser
        ? colorScheme.onPrimaryContainer
        : colorScheme.onSurface;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.85,
        ),
        decoration: BoxDecoration(
          color: bubbleColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              entry.text,
              style: theme.textTheme.bodyLarge?.copyWith(color: textColor),
            ),
            if (entry.meta.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                entry.meta,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _BottomControlDock extends StatelessWidget {
  const _BottomControlDock({
    required this.controller,
    required this.textController,
    required this.onSubmitText,
  });

  final ChatController controller;
  final TextEditingController textController;
  final VoidCallback onSubmitText;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isRecording = controller.isRecording;
    final connecting = controller.isConnectingMic;
    final showMeter = controller.isHandsFree || isRecording;
    final meterColor = controller.isAutoRecording
        ? const Color(0xFF16A34A)
        : isRecording
        ? const Color(0xFFDC2626)
        : colorScheme.outline;

    return Material(
      elevation: 3,
      color: colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Listener(
                      key: const Key('hold_to_talk_button'),
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (_) => controller.pressTalk(),
                      onPointerUp: (_) => controller.releaseTalk(),
                      onPointerCancel: (_) => controller.releaseTalk(),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 100),
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        decoration: BoxDecoration(
                          color: connecting
                              ? const Color(0xFF92400E)
                              : controller.isAutoRecording
                              ? const Color(0xFF16A34A)
                              : isRecording
                              ? const Color(0xFFDC2626)
                              : controller.isHandsFree
                              ? const Color(0xFF15803D)
                              : const Color(0xFF2563EB),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              connecting
                                  ? Icons.hourglass_top
                                  : isRecording
                                  ? Icons.mic
                                  : controller.isHandsFree
                                  ? Icons.hearing
                                  : Icons.mic_none,
                              color: Colors.white,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                connecting
                                    ? l10n.connectingMic
                                    : controller.isAutoRecording
                                    ? l10n.listeningHandsFree
                                    : isRecording
                                    ? l10n.releaseToSend
                                    : controller.waitingForReply
                                    ? l10n.speakingMicPaused
                                    : controller.isHandsFree
                                    ? l10n.handsFreeActiveSpeak
                                    : l10n.holdToTalk,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (controller.isTurnActive) ...[
                    const SizedBox(width: 8),
                    IconButton.filledTonal(
                      key: const Key('stop_turn_button'),
                      tooltip: l10n.stopSpeaking,
                      onPressed: () =>
                          controller.interrupt(resumeHandsFree: true),
                      icon: const Icon(Icons.stop_rounded),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Opacity(
                opacity: showMeter ? 1.0 : 0.0,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: SizedBox(
                    height: 5,
                    child: LinearProgressIndicator(
                      value: controller.meterLevel,
                      backgroundColor: colorScheme.surfaceContainerHighest,
                      valueColor: AlwaysStoppedAnimation<Color>(meterColor),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('chat_text_input'),
                      controller: textController,
                      readOnly: controller.sendingDraft,
                      textInputAction: TextInputAction.send,
                      onSubmitted:
                          controller.isCallActive || controller.sendingDraft
                          ? null
                          : (_) => onSubmitText(),
                      decoration: InputDecoration(
                        hintText: l10n.typeMessageHint,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const Key('send_text_button'),
                    onPressed:
                        controller.isCallActive || controller.sendingDraft
                        ? null
                        : onSubmitText,
                    child: Text(l10n.send),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: 18,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.translateStatus(controller.statusText),
                        key: const Key('status_text'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (controller.isCompacting)
                      Text(
                        l10n.compacting,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.primary,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
