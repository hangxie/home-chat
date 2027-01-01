import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/android_hands_free.dart';
import 'package:home_chat/audio/audio_recorder_service.dart';
import 'package:home_chat/audio/audio_session_manager.dart';
import 'package:home_chat/audio/pcm_audio_player.dart';
import 'package:home_chat/core/conversation_models.dart';
import 'package:home_chat/services/http_transport.dart';
import 'package:home_chat/services/llm_service.dart';
import 'package:home_chat/services/settings_store.dart';
import 'package:home_chat/services/stt_service.dart';
import 'package:home_chat/services/tts_service.dart';
import 'package:home_chat/state/chat_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemoryTokenStorage implements TokenStorage {
  final Map<String, String> _map = {};

  @override
  Future<String?> read(String key) async => _map[key];

  @override
  Future<void> write(String key, String value) async => _map[key] = value;

  @override
  Future<void> delete(String key) async => _map.remove(key);
}

class _FakeHandsFreeService implements HandsFreeService {
  final events = StreamController<AudioInterruptionEvent>.broadcast(sync: true);
  bool failStart = false;
  int stops = 0;
  int releases = 0;
  Future<void> Function(bool)? call;

  @override
  Stream<AudioInterruptionEvent> get interruptions => events.stream;

  @override
  Future<bool> start(Future<void> Function(bool) onCall) async {
    if (failStart) throw StateError('Service unavailable');
    call = onCall;
    return false;
  }

  @override
  Future<void> stop() async {
    stops++;
    call = null;
  }

  @override
  Future<void> releaseFocus() async {
    releases++;
  }

  void navigation(bool begin) =>
      events.add(AudioInterruptionEvent(begin, AudioInterruptionType.pause));
}

class _FakeAudioSession implements AudioSessionConfigurator {
  final requests = <(bool, bool)>[];
  @override
  Future<void> ensureConfigured({
    bool voiceCommunication = false,
    bool renewFocus = false,
  }) async {
    requests.add((voiceCommunication, renewFocus));
  }
}

class _FakeAudioCapture implements AudioCapture {
  @override
  bool get usesCommunicationRoute => true;

  StreamController<Uint8List>? _controller;
  Completer<bool>? permissionGate;
  int startCount = 0;
  int stopCount = 0;

  @override
  Future<bool> hasPermission() async {
    if (permissionGate != null) return permissionGate!.future;
    return true;
  }

  @override
  Future<Stream<Uint8List>> startPcmStream({
    bool handsFree = false,
    int sampleRate = 16000,
    bool voiceCommunication = false,
  }) async {
    startCount++;
    if (failStart) throw StateError('mic busy');
    _controller = StreamController<Uint8List>.broadcast();
    return _controller!.stream;
  }

  void emitPcm(Uint8List bytes) {
    _controller?.add(bytes);
  }

  /// Simulate the OS/emulator unexpectedly closing the audio stream.
  Future<void> simulateUnexpectedClose() async {
    await _controller?.close();
    _controller = null;
  }

  @override
  bool holdingBluetooth = false;
  bool bluetooth = false;
  Completer<void>? releaseGate;
  final releasing = Completer<void>();
  bool failStart = false;

  @override
  Future<void> releaseBluetooth() async {
    holdingBluetooth = false;
    if (!releasing.isCompleted) releasing.complete();
    await releaseGate?.future;
  }

  @override
  Future<void> stop({bool keepBluetooth = false}) async {
    holdingBluetooth = bluetooth && keepBluetooth;
    stopCount++;
    await _controller?.close();
    _controller = null;
  }

  @override
  Future<void> dispose() => stop();
}

class _FakePcmPlayer implements PcmPlayback {
  final voiceRoutes = <bool>[];
  final firstChunk = Completer<void>();
  Completer<void>? playbackGate;
  final List<Uint8List> playedChunks = [];
  int stopCount = 0;
  Completer<void>? stopGate;
  final pauses = <bool>[];

  @override
  Future<void> setPaused(bool paused) async => pauses.add(paused);

  bool _playing = false;

  @override
  bool get isPlaying => _playing;

  @override
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = 24000,
    bool voiceCommunication = false,
  }) async {
    _playing = true;
    voiceRoutes.add(voiceCommunication);
    playedChunks.add(pcmBytes);
    if (!firstChunk.isCompleted) firstChunk.complete();
    await playbackGate?.future;
  }

  @override
  Future<void> finishStream() async {
    _playing = false;
  }

  @override
  Future<void> stop() async {
    stopCount++;
    await stopGate?.future;
    _playing = false;
  }

  @override
  Future<void> dispose() => stop();
}

class _FakeWakeLock implements WakeLockService {
  bool enabled = false;

  @override
  Future<void> setEnabled(bool enabled) async {
    this.enabled = enabled;
  }
}

void main() {
  late HttpServer server;
  late HttpTransport transport;
  late _FakeAudioCapture capture;
  late _FakePcmPlayer player;
  late _FakeAudioSession session;
  late _FakeHandsFreeService service;
  late _FakeWakeLock wakeLock;
  late ChatController controller;

  bool pauseMidLlm = false;
  Completer<void>? llmGate;
  int promptTokens = 100;
  int summarizeCalls = 0;

  setUp(() async {
    pauseMidLlm = false;
    llmGate = null;
    promptTokens = 100;
    summarizeCalls = 0;

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = SettingsStore(
      preferences: prefs,
      tokenStorage: _InMemoryTokenStorage(),
    );

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final path = req.uri.path;
      final raw = await req.fold<List<int>>([], (a, b) => a..addAll(b));

      if (path == '/v1/models') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'data': [
                {'id': 'served-qwen-model'},
                {'id': 'backup-model'},
              ],
            }),
          );
        await req.response.close();
        return;
      }

      if (path == '/v1/audio/voices') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'voices': ['vivian'],
            }),
          );
        await req.response.close();
        return;
      }

      if (path == '/v1/audio/transcriptions') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({'text': 'How is the weather?', 'language': 'en'}),
          );
        await req.response.close();
        return;
      }

      if (path == '/v1/chat/completions') {
        final body = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
        if (body['stream'] != true) {
          summarizeCalls++;
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'choices': [
                  {
                    'message': {
                      'role': 'assistant',
                      'content': 'Earlier weather chat.',
                    },
                  },
                ],
              }),
            );
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..bufferOutput = false
          ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
        req.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'It is sunny today. '},
              },
            ],
          })}\n\n',
        );
        await req.response.flush();
        if (pauseMidLlm) {
          llmGate = Completer<void>();
          await llmGate!.future.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        }
        try {
          req.response.write(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'Enjoy your walk!'},
                },
              ],
            })}\n\n',
          );
          req.response.write(
            'data: ${jsonEncode({
              'choices': [],
              'usage': {
                'prompt_tokens': promptTokens,
                'completion_tokens': 20,
                'prompt_tokens_details': {'cached_tokens': 64},
              },
            })}\n\n',
          );
          req.response.write('data: [DONE]\n\n');
          await req.response.close();
        } catch (_) {}
        return;
      }

      if (path == '/v1/audio/speech') {
        req.response
          ..statusCode = 200
          ..bufferOutput = false
          ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
        final pcm = Uint8List.fromList(List<int>.filled(64, 1));
        req.response.write(
          'data: ${jsonEncode({'type': 'speech.audio.delta', 'audio': base64Encode(pcm)})}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode({'type': 'speech.audio.done'})}\n\n',
        );
        await req.response.close();
        return;
      }

      req.response.statusCode = 404;
      await req.response.close();
    });

    final baseUrl = 'http://${server.address.host}:${server.port}/v1';
    transport = HttpTransport();
    capture = _FakeAudioCapture();
    player = _FakePcmPlayer();
    session = _FakeAudioSession();
    service = _FakeHandsFreeService();
    wakeLock = _FakeWakeLock();

    controller = ChatController(
      settingsStore: store,
      sttService: SttService(transport),
      llmService: LlmService(transport),
      ttsService: TtsService(transport),
      audioSession: session,
      handsFreeService: service,
      audioCapture: capture,
      pcmPlayer: player,
      wakeLock: wakeLock,
    );
    await controller.updateSettings(
      AppSettings(
        sttUrl: baseUrl,
        llmUrl: baseUrl,
        ttsUrl: baseUrl,
        selectedVoice: 'vivian',
        contextTokens: 500,
      ),
    );
  });

  tearDown(() async {
    controller.dispose();
    expect(service.events.hasListener, isFalse);
    await service.events.close();
    transport.close(force: true);
    await server.close(force: true);
  });

  test(
    'sendText runs LLM -> Chunker -> TTS -> PCM playback and records metrics',
    () async {
      await controller.sendText('Hello');

      expect(controller.log.length, 2);
      expect(controller.log[0].role, ChatRole.user);
      expect(controller.log[0].text, 'Hello');
      expect(controller.log[1].role, ChatRole.assistant);
      expect(controller.log[1].text, 'It is sunny today. Enjoy your walk!');
      expect(controller.log[1].meta, contains('prompt 100 tokens, 64 cached'));
      expect(controller.log[1].meta, contains('pcm'));
      expect(player.playedChunks.length, 2); // Two sentences synthesized
      expect(controller.history.length, 2);
    },
  );

  test('double send during audio setup accepts only one draft', () async {
    player.stopGate = Completer<void>();
    player.playbackGate = Completer<void>();
    var accepted = 0;
    Future<void> send() =>
        controller.sendText('Hello', onAccepted: () => accepted++);
    final first = send();
    final second = send();
    expect(controller.sendingDraft, isTrue);
    expect(player.stopCount, 1);
    player.stopGate!.complete();
    await player.firstChunk.future.timeout(const Duration(seconds: 2));
    expect(controller.sendingDraft, isFalse);
    player.playbackGate!.complete();
    await Future.wait([first, second]);
    expect(accepted, 1);
    expect(controller.log, hasLength(2));
    expect(controller.history, hasLength(2));
  });

  test('short standalone press releases focus without a reply', () async {
    capture.bluetooth = true;
    await controller.pressTalk();
    await controller.releaseTalk();
    expect(service.releases, 1);
    expect(controller.log, isEmpty);
    expect(capture.holdingBluetooth, isFalse);
  });

  test('failed standalone mic start releases focus', () async {
    capture.failStart = true;
    await controller.pressTalk();
    await controller.releaseTalk();
    expect(service.releases, 1);
    expect(controller.isRecording, isFalse);
    expect(controller.statusText, contains('mic busy'));
  });

  test('new press waits for Bluetooth reset and keeps its focus', () async {
    capture.bluetooth = true;
    capture.releaseGate = Completer<void>();
    await controller.pressTalk();
    capture.emitPcm(Uint8List(12800));
    await Future<void>.delayed(const Duration(milliseconds: 340));
    final reply = controller.releaseTalk();
    await capture.releasing.future.timeout(const Duration(seconds: 2));
    final requests = session.requests.length;
    final nextPress = controller.pressTalk();
    await Future<void>.delayed(Duration.zero);
    expect(session.requests, hasLength(requests));
    expect(capture.startCount, 1);
    capture.releaseGate!.complete();
    await Future.wait([reply, nextPress]);
    expect(capture.startCount, 2);
    expect(controller.isRecording, isTrue);
    expect(service.releases, 0);
    await controller.releaseTalk();
    expect(service.releases, 1);
  });

  test('interrupt() barges in, stops playback, and preserves partial reply with ellipsis', () async {
    pauseMidLlm = true;
    final turnFuture = controller.sendText('Tell me a story');

    // Wait until the first delta reaches the UI.
    while (controller.log.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await controller.interrupt();
    llmGate?.complete();
    await turnFuture;

    expect(player.stopCount, greaterThanOrEqualTo(1));
    expect(controller.log[1].meta, contains('(interrupted)'));
    expect(controller.history.last.content, endsWith(' …'));
  });

  test(
    'background compaction folds older turns while keeping latest 4 messages',
    () async {
      // Run 3 turns (6 messages) with the 3rd exceeding contextTokens (500).
      await controller.sendText('Turn 1');
      await controller.sendText('Turn 2');
      promptTokens = 600;
      await controller.sendText('Turn 3');

      // Wait for background compaction to complete.
      for (var i = 0; i < 40 && controller.summary.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      expect(summarizeCalls, 1);
      expect(controller.summary, 'Earlier weather chat.');
      expect(controller.history.length, 4);
    },
  );

  test(
    'toggleHandsFree enables wake-lock and newConversation resets state',
    () async {
      await controller.toggleHandsFree();
      expect(controller.isHandsFree, isTrue);
      expect(wakeLock.enabled, isTrue);
      expect(controller.statusText, 'Hands-free: listening for speech');

      await controller.sendText('Hi');
      expect(controller.log, isNotEmpty);

      await controller.newConversation();
      expect(controller.log, isEmpty);
      expect(controller.history, isEmpty);
      expect(controller.summary, isEmpty);

      await controller.toggleHandsFree();
      expect(controller.isHandsFree, isFalse);
      expect(wakeLock.enabled, isFalse);
    },
  );

  test(
    'push-to-talk renews media focus once after closing the call route',
    () async {
      await controller.updateSettings(
        controller.settings.copyWith(handsFreeBargeIn: true),
      );
      await controller.pressTalk();
      capture.emitPcm(Uint8List(12800));
      await Future<void>.delayed(const Duration(milliseconds: 340));
      await controller.releaseTalk();
      expect(capture.stopCount, 1);
      for (var i = 0; i < 100 && controller.history.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(session.requests, [(true, false), (false, true)]);
      expect(player.voiceRoutes, [false, false]);
      expect(capture.startCount, 1);
    },
  );

  test('Bluetooth push-to-talk stops the mic and retains voice playback for the whole reply', () async {
    capture.bluetooth = true;
    await controller.pressTalk();
    capture.emitPcm(Uint8List(12800));
    await Future<void>.delayed(const Duration(milliseconds: 340));
    await controller.releaseTalk();
    expect(capture.stopCount, 1);
    expect(capture.startCount, 1);
    expect(player.voiceRoutes, [true, true]);
    expect(session.requests.last, (true, false));
    expect(capture.holdingBluetooth, isFalse);
  });

  test('enabling hands-free waits for the Bluetooth reply to drain', () async {
    capture.bluetooth = true;
    await controller.updateSettings(
      controller.settings.copyWith(handsFreeBargeIn: true),
    );
    await controller.pressTalk();
    capture.emitPcm(Uint8List(12800));
    await Future<void>.delayed(const Duration(milliseconds: 340));
    player.playbackGate = Completer<void>();
    final reply = controller.releaseTalk();
    await player.firstChunk.future.timeout(const Duration(seconds: 2));
    await controller.toggleHandsFree();
    expect(controller.waitingForReply, isTrue);
    expect(capture.holdingBluetooth, isTrue);
    expect(capture.startCount, 1);
    player.playbackGate!.complete();
    await reply;
    expect(player.voiceRoutes, [true, true]);
    expect(capture.startCount, 2);
    expect(controller.waitingForReply, isFalse);
    expect(controller.isHandsFree, isTrue);
  });

  test('disabling hands-free stops capture but keeps Bluetooth until playback ends', () async {
    capture.bluetooth = true;
    await controller.updateSettings(
      controller.settings.copyWith(handsFreeBargeIn: true),
    );
    await controller.toggleHandsFree();
    player.playbackGate = Completer<void>();
    final reply = controller.sendText('Hello');
    await player.firstChunk.future.timeout(const Duration(seconds: 2));
    await controller.toggleHandsFree();
    expect(controller.isHandsFree, isFalse);
    expect(capture.stopCount, 1);
    expect(capture.holdingBluetooth, isTrue);
    expect(service.releases, 0);
    service.navigation(true);
    service.navigation(false);
    expect(player.pauses, [true, false]);
    player.playbackGate!.complete();
    await reply;
    expect(player.voiceRoutes, [true, true]);
    expect(capture.holdingBluetooth, isFalse);
    expect(capture.startCount, 1);
  });

  test('pressTalk does not stick recording when pointer cancels during permission dialog', () async {
    capture.permissionGate = Completer<bool>();
    final pressFuture = controller.pressTalk();
    expect(controller.isConnectingMic, isTrue);
    expect(controller.isRecording, isFalse);

    // Simulate Android permission dialog triggering onPointerCancel -> releaseTalk().
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await controller.releaseTalk();

    expect(controller.isConnectingMic, isFalse);
    // User grants permission in the OS dialog.
    capture.permissionGate!.complete(true);
    await pressFuture;

    expect(controller.isRecording, isFalse);
    expect(controller.statusText, 'Microphone ready — hold to talk.');
    expect(service.releases, 1);
  });

  test('refreshLlmModels fetches /models and auto-selects when current model is missing', () async {
    expect(controller.llmModels, ['served-qwen-model', 'backup-model']);
    expect(controller.settings.llmModel, 'served-qwen-model');

    // Explicit valid selection is preserved across refresh.
    await controller.updateSettings(
      controller.settings.copyWith(llmModel: 'backup-model'),
    );
    await controller.refreshLlmModels(silent: true);
    expect(controller.settings.llmModel, 'backup-model');

    // Non-existent model falls back to the first served model.
    await controller.updateSettings(
      controller.settings.copyWith(llmModel: 'deleted-model'),
    );
    await controller.refreshLlmModels(silent: true);
    expect(controller.settings.llmModel, 'served-qwen-model');
  });

  test(
    'a call during send preserves the draft and keeps focus released',
    () async {
      await controller.toggleHandsFree();
      final requests = session.requests.length;
      player.stopGate = Completer<void>();
      var accepted = false;
      final send = controller.sendText(
        'Draft',
        onAccepted: () => accepted = true,
      );
      final call = service.call!(true);
      player.stopGate!.complete();
      await Future.wait([send, call]);
      expect(accepted, isFalse);
      expect(controller.sendingDraft, isFalse);
      expect(controller.isTurnActive, isFalse);
      expect(session.requests, hasLength(requests));
      expect(service.releases, 1);
    },
  );

  test(
    'phone call releases the mic and resumes only if still enabled',
    () async {
      await controller.toggleHandsFree();
      await service.call!(true);
      expect(service.releases, 1);
      expect(capture.stopCount, 1);
      expect(controller.isHandsFree, isTrue);
      expect(controller.statusText, contains('paused'));
      await controller.pressTalk();
      expect(capture.startCount, 1);
      await controller.onCallChanged(false);
      expect(capture.startCount, 2);
      expect(controller.statusText, contains('listening'));
      await controller.onCallChanged(true);
      await controller.toggleHandsFree();
      await controller.onCallChanged(false);
      expect(capture.startCount, 2);
      expect(controller.isHandsFree, isFalse);
    },
  );

  test(
    'Android uses call audio only while the headset mic is active',
    () async {
      await controller.updateSettings(
        controller.settings.copyWith(handsFreeBargeIn: true),
      );
      await controller.sendText('Hello');
      expect(player.voiceRoutes, [false, false]);

      player.voiceRoutes.clear();
      await controller.toggleHandsFree();
      await controller.sendText('Hello');
      expect(player.voiceRoutes, [true, true]);
    },
  );

  test('default hands-free holds Bluetooth for playback then releases it before listening', () async {
    capture.bluetooth = true;
    await controller.toggleHandsFree();
    expect(controller.settings.handsFreeBargeIn, isFalse);
    player.playbackGate = Completer<void>();
    final reply = controller.sendText('Hello');
    await player.firstChunk.future.timeout(const Duration(seconds: 2));
    expect(capture.stopCount, 1);
    expect(capture.holdingBluetooth, isTrue);
    expect(session.requests.last, (true, false));
    player.playbackGate!.complete();
    await reply;
    expect(player.voiceRoutes, [true, true]);
    expect(capture.holdingBluetooth, isFalse);
    expect(capture.startCount, 2);
  });

  test(
    'permanent focus loss cancels the producer and prevents later TTS packets',
    () async {
      capture.bluetooth = true;
      await controller.toggleHandsFree();
      player.playbackGate = Completer<void>();
      final reply = controller.sendText('Hello');
      await player.firstChunk.future.timeout(const Duration(seconds: 2));
      final requests = session.requests.length;
      service.events.add(
        AudioInterruptionEvent(true, AudioInterruptionType.unknown),
      );
      await Future<void>.delayed(Duration.zero);
      player.playbackGate!.complete();
      await reply;
      expect(controller.isTurnActive, isFalse);
      expect(player.playedChunks, hasLength(1));
      expect(player.isPlaying, isFalse);
      expect(capture.holdingBluetooth, isFalse);
      expect(capture.startCount, 2);
      expect(session.requests, hasLength(requests));
    },
  );

  test(
    'releasing a quick press during interruption reopens hands-free',
    () async {
      capture.bluetooth = true;
      await controller.toggleHandsFree();
      player.playbackGate = Completer<void>();
      final reply = controller.sendText('Hello');
      await player.firstChunk.future.timeout(const Duration(seconds: 2));
      player.stopGate = Completer<void>();
      final press = controller.pressTalk();
      await controller.releaseTalk();
      player.stopGate!.complete();
      await press;
      player.playbackGate!.complete();
      await reply;
      expect(controller.isRecording, isFalse);
      expect(controller.isHandsFree, isTrue);
      expect(capture.startCount, 2);
      expect(capture.holdingBluetooth, isFalse);
      expect(controller.statusText, contains('listening'));
    },
  );

  for (final ptt in [false, true]) {
    test(
      'navigation pauses and resumes ${ptt ? "push-to-talk" : "typed"} replies without hands-free',
      () async {
        player.playbackGate = Completer<void>();
        if (ptt) {
          capture.bluetooth = true;
          await controller.pressTalk();
          capture.emitPcm(Uint8List(12800));
          await Future<void>.delayed(const Duration(milliseconds: 340));
        }
        final reply = ptt
            ? controller.releaseTalk()
            : controller.sendText('Hello');
        await player.firstChunk.future.timeout(const Duration(seconds: 2));
        service.navigation(true);
        service.navigation(false);
        expect(player.pauses, [true, false]);
        player.playbackGate!.complete();
        await reply;
        expect(service.releases, 1);
        expect(player.playedChunks, hasLength(2));
      },
    );
  }

  test(
    'disabling hands-free during thinking retains focus until the last packet',
    () async {
      capture.bluetooth = true;
      await controller.toggleHandsFree();
      player.playbackGate = Completer<void>();
      final accepted = Completer<void>();
      final reply = controller.sendText('Hello', onAccepted: accepted.complete);
      await accepted.future;
      expect(player.isPlaying, isFalse);
      await controller.toggleHandsFree();
      expect(service.stops, 1);
      expect(service.releases, 0);
      await player.firstChunk.future.timeout(const Duration(seconds: 2));
      service.navigation(true);
      service.navigation(false);
      expect(player.pauses, [true, false]);
      player.playbackGate!.complete();
      await reply;
      expect(player.voiceRoutes, [true, true]);
      expect(service.releases, 1);
      expect(capture.holdingBluetooth, isFalse);
    },
  );

  test(
    'service start failure releases resources and leaves the mic off',
    () async {
      service.failStart = true;
      await controller.toggleHandsFree();
      expect(controller.isHandsFree, isFalse);
      expect(controller.statusText, contains('Service unavailable'));
      expect(service.stops, 1);
      expect(service.releases, 1);
      expect(capture.startCount, 0);
      expect(wakeLock.enabled, isFalse);
    },
  );

  test(
    'half-duplex hands-free pauses mic during turn and resumes cleanly after',
    () async {
      await controller.toggleHandsFree();
      expect(capture.startCount, 1);
      expect(controller.settings.handsFreeBargeIn, isFalse);

      await controller.sendText('Hello');

      // Mic was stopped for the turn, then restarted after the 250 ms cooldown.
      expect(capture.stopCount, greaterThanOrEqualTo(1));
      expect(capture.startCount, 2);
      expect(controller.isHandsFree, isTrue);
      expect(controller.statusText, 'Hands-free: listening for speech');
    },
  );

  test('unexpected mic stream close recovers automatically while hands-free is idle', () async {
    await controller.toggleHandsFree();
    expect(capture.startCount, 1);

    await capture.simulateUnexpectedClose();
    for (var i = 0; i < 20 && capture.startCount < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(capture.startCount, 2);
    expect(controller.isHandsFree, isTrue);
  });
}
