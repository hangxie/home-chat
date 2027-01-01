import 'dart:async';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/android_hands_free.dart';
import 'package:home_chat/audio/audio_recorder_service.dart';
import 'package:home_chat/audio/audio_session_manager.dart';
import 'package:home_chat/audio/pcm_audio_player.dart';
import 'package:home_chat/main.dart';
import 'package:home_chat/services/http_transport.dart';
import 'package:home_chat/services/llm_service.dart';
import 'package:home_chat/services/settings_store.dart';
import 'package:home_chat/services/stt_service.dart';
import 'package:home_chat/services/tts_service.dart';
import 'package:home_chat/state/chat_controller.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemTokens implements TokenStorage {
  final Map<String, String> _store = {};

  @override
  Future<void> delete(String key) async => _store.remove(key);

  @override
  Future<String?> read(String key) async => _store[key];

  @override
  Future<void> write(String key, String value) async => _store[key] = value;
}

class _NoopSession implements AudioSessionConfigurator {
  @override
  Future<void> ensureConfigured({
    bool voiceCommunication = false,
    bool renewFocus = false,
  }) async {}
}

class _NoopCapture implements AudioCapture {
  final permission = Completer<bool>();
  @override
  bool get usesCommunicationRoute => false;

  StreamController<Uint8List>? _controller;

  @override
  Future<void> dispose() => stop();

  @override
  Future<bool> hasPermission() => permission.future;

  @override
  Future<Stream<Uint8List>> startPcmStream({
    bool handsFree = false,
    int sampleRate = 16000,
    bool voiceCommunication = false,
  }) async {
    _controller = StreamController<Uint8List>.broadcast();
    return _controller!.stream;
  }

  @override
  bool holdingBluetooth = false;
  bool bluetooth = false;

  @override
  Future<void> releaseBluetooth() async {
    holdingBluetooth = false;
  }

  @override
  Future<void> stop({bool keepBluetooth = false}) async {
    holdingBluetooth = bluetooth && keepBluetooth;
    await _controller?.close();
    _controller = null;
  }
}

class _NoopPlayer implements PcmPlayback {
  @override
  Future<void> setPaused(bool paused) async {}

  @override
  bool get isPlaying => false;

  @override
  Future<void> dispose() async {}

  @override
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = 24000,
    bool voiceCommunication = false,
  }) async {}

  @override
  Future<void> finishStream() async {}

  @override
  Future<void> stop() async {}
}

class _NoopWakeLock implements WakeLockService {
  @override
  Future<void> setEnabled(bool enabled) async {}
}

class _InCallService extends Fake implements HandsFreeService {
  @override
  Stream<AudioInterruptionEvent> get interruptions => const Stream.empty();
  @override
  Future<bool> start(Future<void> Function(bool) onCall) async => true;
  @override
  Future<void> stop() async {}
  @override
  Future<void> releaseFocus() async {}
}

void main() {
  late HttpTransport transport;
  late ChatController controller;
  late _NoopCapture capture;
  Future<void> mount(WidgetTester tester, {HandsFreeService? service}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore(preferences: prefs, tokenStorage: _MemTokens());
    transport = HttpTransport();
    capture = _NoopCapture();
    controller = ChatController(
      handsFreeService: service,
      settingsStore: store,
      sttService: SttService(transport),
      llmService: LlmService(transport),
      ttsService: TtsService(transport),
      audioSession: _NoopSession(),
      audioCapture: capture,
      pcmPlayer: _NoopPlayer(),
      wakeLock: _NoopWakeLock(),
    );

    await tester.pumpWidget(HomeChatApp(controller: controller));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a phone call blocks keyboard and button sends without clearing the draft',
    (tester) async {
      await mount(tester, service: _InCallService());
      capture.permission.complete(true);
      await tester.tap(find.byKey(const Key('handsfree_button')));
      await tester.pumpAndSettle();
      expect(controller.isCallActive, isTrue);
      final input = find.byKey(const Key('chat_text_input'));
      await tester.enterText(input, 'Keep this draft');
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.tap(find.byKey(const Key('send_text_button')));
      await tester.pumpAndSettle();
      expect(find.text('Keep this draft'), findsOneWidget);
      expect(controller.log, isEmpty);
      await tester.tap(find.byKey(const Key('handsfree_button')));
      await tester.pumpAndSettle();
      expect(controller.isCallActive, isFalse);
      expect(find.text('Keep this draft'), findsOneWidget);
      controller.dispose();
      transport.close(force: true);
    },
  );

  testWidgets(
    'HomeChat renders chat controls and opens Settings with voice reference options',
    (tester) async {
      await mount(tester);

      expect(find.text('HomeChat'), findsOneWidget);
      expect(find.byKey(const Key('hold_to_talk_button')), findsOneWidget);
      expect(find.byKey(const Key('handsfree_button')), findsOneWidget);
      expect(find.byKey(const Key('chat_text_input')), findsOneWidget);

      final press = await tester.startGesture(
        tester.getCenter(find.byKey(const Key('hold_to_talk_button'))),
      );
      await tester.pump();
      expect(find.text('Connecting mic…'), findsOneWidget);
      capture.permission.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Release to send'), findsOneWidget);
      await press.up();
      await tester.pumpAndSettle();
      expect(controller.isTalkPressed, isFalse);
      expect(controller.isRecording, isFalse);

      // Toggle hands-free on and verify status text updates.
      await tester.tap(find.byKey(const Key('handsfree_button')));
      await tester.pumpAndSettle();
      expect(controller.isHandsFree, isTrue, reason: controller.statusText);
      expect(find.text('Hands-free: listening for speech'), findsOneWidget);

      // Open Settings screen.
      await tester.tap(find.byKey(const Key('settings_button')));
      await tester.pumpAndSettle();

      expect(find.text('Settings'), findsOneWidget);
      expect(find.byKey(const Key('ui_language_selector')), findsOneWidget);

      // Switch to Voice Reference mode and verify cloning fields appear.
      await tester.tap(find.text('Voice Reference'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('record_ref_button')), findsOneWidget);
      expect(find.byKey(const Key('pick_ref_button')), findsOneWidget);
      expect(find.byKey(const Key('ref_text_input')), findsOneWidget);

      // Scroll to the custom system prompt field, enter text, and save back to chat screen.
      await tester.scrollUntilVisible(
        find.byKey(const Key('system_prompt_input')),
        200,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.enterText(
        find.byKey(const Key('system_prompt_input')),
        'Speak like a pirate.',
      );
      await tester.tap(find.byKey(const Key('save_settings_button')));
      await tester.pumpAndSettle();

      expect(controller.settings.systemPrompt, 'Speak like a pirate.');
      expect(controller.settings.voiceMode, VoiceMode.voiceReference);

      // Switch UI language to Chinese in Settings and verify immediate UI update.
      await tester.tap(find.byKey(const Key('settings_button')));
      await tester.pumpAndSettle();

      expect(controller.settings.uiLanguage, UiLanguage.system);
      await tester.tap(find.text('中文'));
      await tester.pumpAndSettle();

      expect(controller.settings.uiLanguage, UiLanguage.zh);
      expect(find.text('设置'), findsOneWidget);
      expect(find.text('保存'), findsOneWidget);

      await tester.tap(find.byKey(const Key('save_settings_button')));
      await tester.pumpAndSettle();

      expect(find.text('发送'), findsOneWidget);
      expect(find.text('免提：正在等待说话'), findsOneWidget);

      controller.dispose();
      transport.close(force: true);
    },
  );
}
