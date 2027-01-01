import 'dart:async';
import 'dart:collection';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../audio/android_hands_free.dart';
import '../audio/audio_recorder_service.dart';
import '../audio/audio_session_manager.dart';
import '../audio/pcm_audio_player.dart';
import '../core/constants.dart';
import '../core/conversation_models.dart';
import '../core/language_detector.dart';
import '../core/text_chunker.dart';
import '../core/vad_detector.dart';
import '../core/wav_encoder.dart';
import '../services/http_transport.dart';
import '../services/llm_service.dart';
import '../services/settings_store.dart';
import '../services/stt_service.dart';
import '../services/tts_service.dart';

/// Abstraction over screen wake-lock so tests don't require platform channels.
abstract class WakeLockService {
  Future<void> setEnabled(bool enabled);
}

class NativeWakeLockService implements WakeLockService {
  @override
  Future<void> setEnabled(bool enabled) async {
    try {
      await WakelockPlus.toggle(enable: enabled);
    } catch (_) {
      // Ignore unsupported environments.
    }
  }
}

class _ActiveTurn {
  _ActiveTurn({
    required this.cancelToken,
    required this.summaryAtStart,
    required this.startedAt,
    required this.voicePlayback,
    this.userContent = '',
    this.recordedBytes,
    this.releasedAt,
  });

  final CancelToken cancelToken;
  final String summaryAtStart;
  final Stopwatch startedAt;
  final bool voicePlayback;
  Future<void>? stoppingCapture;
  final int? recordedBytes;
  final DateTime? releasedAt;

  String userContent;
  String? userEntryId;
  String reply = '';
  String? botEntryId;
  int audioBytes = 0;
  bool cancelled = false;
  bool shouldCompact = false;
  bool finished = false;
}

/// Central controller for Voice Chat: recording, hands-free VAD, direct STT->LLM->TTS
/// streaming, barge-in interruption, and background conversation compaction.
class ChatController extends ChangeNotifier {
  ChatController({
    required this._settingsStore,
    required this._sttService,
    required this._llmService,
    required this._ttsService,
    required this._audioSession,
    required this._audioCapture,
    required this._pcmPlayer,
    this.handsFreeService,
    WakeLockService? wakeLock,
    VadConfig vadConfig = const VadConfig(),
  }) : _wakeLock = wakeLock ?? NativeWakeLockService(),
       _vad = VadDetector(config: vadConfig) {
    _focus = handsFreeService?.interruptions.listen(_onFocusChanged);
  }

  StreamSubscription<AudioInterruptionEvent>? _focus;

  Future<void> _onFocusChanged(AudioInterruptionEvent event) async {
    if (event.begin && event.type == AudioInterruptionType.unknown) {
      // Android AUDIOFOCUS_LOSS has no matching gain. Cancel the producer
      // as well as the player so a later packet cannot restart speech.
      if (_activeTurn == null) return;
      await interrupt();
      if (_activeTurn != null || _callActive || _talkPressed) return;
      if (_isHandsFree && !_micActive) {
        // Do not take focus back from the other app just to listen.
        await _resumeHandsFreeMic(requestFocus: false);
      }
      if (_activeTurn == null) _setIdleStatus();
    } else if (_pcmPlayer.isPlaying) {
      // Android Auto may take transient focus while connecting SCO. Only
      // pause existing playback, never the recorder or a future reply.
      await _pcmPlayer.setPaused(event.begin);
    }
  }

  final SettingsStore _settingsStore;
  final SttService _sttService;
  final LlmService _llmService;
  final TtsService _ttsService;
  final AudioSessionConfigurator _audioSession;
  final AudioCapture _audioCapture;
  final PcmPlayback _pcmPlayer;
  final WakeLockService _wakeLock;
  final HandsFreeService? handsFreeService;
  bool _callActive = false;
  bool _toggling = false;
  bool _sendingDraft = false;
  Future<void>? _audioRelease;
  int _callGeneration = 0;
  final VadDetector _vad;

  AppSettings _settings = const AppSettings();
  List<String> _voices = const [];
  bool _loadingVoices = false;
  String? _voicesError;
  List<String> _llmModels = const [];
  bool _loadingLlmModels = false;
  String? _llmModelsError;

  final List<ChatLogEntry> _log = [];
  List<LlmMessage> _history = [];
  String _summary = '';
  bool _compacting = false;
  int _conversationId = 0;
  int _entryCounter = 0;

  // Audio capture state
  StreamSubscription<Uint8List>? _micSub;
  bool _micActive = false;
  bool _isHandsFree = false;
  bool _isManualRecording = false;
  bool _isAutoRecording = false;
  bool _talkPressed = false;
  bool _startingManualRecording = false;
  final List<Uint8List> _utteranceChunks = [];
  DateTime? _utteranceStartedAt;
  int _utteranceId = 0;
  double _meterLevel = 0;
  double _zeroSilenceSeconds = 0;
  DateTime? _lastMicRecoveryAt;
  bool _recoveringMic = false;

  String _statusText = '';
  _ActiveTurn? _activeTurn;

  // Public read-only state
  AppSettings get settings => _settings;
  List<String> get voices => List.unmodifiable(_voices);
  bool get loadingVoices => _loadingVoices;
  String? get voicesError => _voicesError;
  List<String> get llmModels => List.unmodifiable(_llmModels);
  bool get loadingLlmModels => _loadingLlmModels;
  String? get llmModelsError => _llmModelsError;

  List<ChatLogEntry> get log => List.unmodifiable(_log);
  List<LlmMessage> get history => List.unmodifiable(_history);
  String get summary => _summary;
  bool get isCompacting => _compacting;

  bool get sendingDraft => _sendingDraft;
  bool get isCallActive => _callActive;
  bool get isHandsFree => _isHandsFree;
  bool get isConnectingMic =>
      _talkPressed && _startingManualRecording && !_isManualRecording;
  bool get isTalkPressed => _talkPressed;
  bool get waitingForReply =>
      _isHandsFree && !_micActive && _activeTurn != null;
  bool get isRecording => _isManualRecording || _isAutoRecording;
  bool get isAutoRecording => _isAutoRecording;
  bool get isTurnActive => _activeTurn != null;
  double get meterLevel => _meterLevel;
  String get statusText => _statusText;

  /// Load persisted settings and fetch available voices and LLM models.
  Future<void> initialize() async {
    _settings = await _settingsStore.load();
    notifyListeners();
    await Future.wait([
      refreshVoices(silent: true),
      refreshLlmModels(silent: true),
    ]);
  }

  /// Persist updated settings and refresh voices / models if endpoints or tokens changed.
  Future<void> updateSettings(AppSettings next) async {
    final ttsChanged =
        next.normalizedTtsUrl != _settings.normalizedTtsUrl ||
        next.ttsToken != _settings.ttsToken;
    final llmChanged =
        next.normalizedLlmUrl != _settings.normalizedLlmUrl ||
        next.llmToken != _settings.llmToken;
    final bargeInChanged = next.handsFreeBargeIn != _settings.handsFreeBargeIn;
    _settings = next;
    await _settingsStore.save(next);
    notifyListeners();
    if (bargeInChanged && _isHandsFree && _activeTurn == null) {
      await _stopMicStream();
      await _resumeHandsFreeMic();
    }
    await Future.wait([
      if (ttsChanged) refreshVoices(silent: true),
      if (llmChanged) refreshLlmModels(silent: true),
    ]);
  }

  /// Query `GET {llmUrl}/models` and auto-select the first model if unset or missing.
  Future<void> refreshLlmModels({bool silent = false}) async {
    _loadingLlmModels = true;
    _llmModelsError = null;
    notifyListeners();
    try {
      final fetched = await _llmService.fetchModels(_settings);
      _llmModels = fetched;
      if (fetched.isNotEmpty &&
          (_settings.llmModel.trim().isEmpty ||
              !fetched.contains(_settings.llmModel.trim()))) {
        _settings = _settings.copyWith(llmModel: fetched.first);
        await _settingsStore.save(_settings);
      }
    } catch (e) {
      _llmModelsError = e.toString();
      if (!silent) {
        _setStatus('LLM models unavailable: $e');
      }
    } finally {
      _loadingLlmModels = false;
      notifyListeners();
    }
  }

  /// Query `GET {ttsUrl}/audio/voices` and auto-select a default voice if none is set.
  Future<void> refreshVoices({bool silent = false}) async {
    _loadingVoices = true;
    _voicesError = null;
    notifyListeners();
    try {
      final fetched = await _ttsService.fetchVoices(_settings);
      _voices = fetched;
      if (fetched.isNotEmpty &&
          (_settings.selectedVoice.isEmpty ||
              !fetched.contains(_settings.selectedVoice))) {
        _settings = _settings.copyWith(selectedVoice: fetched.first);
        await _settingsStore.save(_settings);
      }
      if (!silent && _statusText.startsWith('Voices unavailable')) {
        _setIdleStatus();
      }
    } catch (e) {
      _voicesError = e.toString();
      if (!silent) {
        _setStatus('Voices unavailable: $e');
      }
    } finally {
      _loadingVoices = false;
      notifyListeners();
    }
  }

  /// Convenience STT call used by Settings to auto-transcribe a voice reference clip.
  Future<String> transcribeClip(
    Uint8List audioBytes, {
    String filename = 'reference.wav',
    String contentType = 'audio/wav',
  }) async {
    final token = CancelToken();
    final result = await _sttService.transcribe(
      audioBytes: audioBytes,
      settings: _settings,
      cancelToken: token,
      filename: filename,
      contentType: contentType,
    );
    return result.text;
  }

  Future<String> testSttConnection(AppSettings candidate) =>
      _sttService.testConnection(candidate);

  Future<String> testLlmConnection(AppSettings candidate) =>
      _llmService.testConnection(candidate);

  Future<String> testTtsConnection(AppSettings candidate) =>
      _ttsService.testConnection(candidate);

  /// Pause or stop continuous mic capture when another flow (like Settings ref recorder) needs it.
  Future<void> suspendMicrophone() async {
    if (_isHandsFree) {
      await toggleHandsFree();
    } else if (_isManualRecording) {
      _isManualRecording = false;
      _utteranceChunks.clear();
      await _stopMicStream();
      await _releaseIdleFocus();
      _setIdleStatus();
    }
  }

  /// Start push-to-talk capture (barge-in if assistant is currently speaking/thinking).
  Future<void> pressTalk() async {
    if (_callActive) return;
    _talkPressed = true;
    if (_isManualRecording || _startingManualRecording) return;
    _startingManualRecording = true;
    notifyListeners();
    try {
      await interrupt();
      if (!_talkPressed) {
        if (_isHandsFree && !_callActive && _activeTurn == null) {
          await _resumeHandsFreeMic();
          if (_isHandsFree && _activeTurn == null) _setIdleStatus();
        }
        return;
      }

      final ok = await _ensureMicStream();
      if (!ok) return;

      if (!_talkPressed) {
        // User released or OS permission dialog cancelled the pointer while starting.
        if (_isHandsFree) {
          _setIdleStatus();
        } else {
          await _stopMicStream();
          _setStatus('Microphone ready — hold to talk.');
        }
        return;
      }

      _utteranceId++;
      _vad.resetUtterance();
      _isAutoRecording = false;
      _isManualRecording = true;
      _utteranceChunks.clear();
      _utteranceStartedAt = DateTime.now();
      _setStatus('Listening…');
    } finally {
      _startingManualRecording = false;
      notifyListeners();
      if (!_isManualRecording) await _releaseIdleFocus();
    }
  }

  /// Finish push-to-talk capture and send the recorded WAV clip to STT.
  Future<void> releaseTalk() async {
    _talkPressed = false;
    if (!_isManualRecording) {
      notifyListeners();
      return;
    }
    final id = _utteranceId;
    final startedAt = _utteranceStartedAt;
    final chunks = List<Uint8List>.of(_utteranceChunks);
    _isManualRecording = false;
    _utteranceChunks.clear();
    _utteranceStartedAt = null;
    final durationSec = startedAt == null
        ? 0.0
        : DateTime.now().difference(startedAt).inMilliseconds / 1000.0;
    final valid =
        durationSec >= AppConstants.minPushToTalkSeconds && chunks.isNotEmpty;
    if (!_isHandsFree) _meterLevel = 0;
    notifyListeners();
    if (!_isHandsFree) {
      await _stopMicStream(keepBluetooth: valid);
    }

    if (!valid) {
      _setStatus('Too short; hold while speaking.');
      await _releaseIdleFocus();
      return;
    }

    final wavBytes = encodeWavPcm16(
      chunks,
      sampleRate: AppConstants.sttSampleRate,
    );
    if (id != _utteranceId || _callActive) {
      if (_activeTurn == null) await _releaseAudio();
      return;
    }
    await _runTurn(wavBytes: wavBytes, releasedAt: DateTime.now());
  }

  /// Toggle Hands-Free mode with adaptive VAD, 0.3s preroll, and screen wake-lock.
  Future<void> toggleHandsFree() async {
    if (_toggling || _talkPressed || _startingManualRecording) return;
    _toggling = true;
    try {
      await _toggleHandsFree();
    } finally {
      _toggling = false;
    }
  }

  Future<void> _toggleHandsFree() async {
    if (!_isHandsFree) {
      final service = handsFreeService;
      if (service != null) {
        try {
          // Android requires mic permission before promoting the service.
          if (!await _audioCapture.hasPermission()) {
            _setStatus('Microphone permission denied.');
            return;
          }
          _callActive = await service.start(onCallChanged);
        } catch (e) {
          await _stopHandsFreeService();
          _setStatus('Hands-free unavailable: $e');
          return;
        }
      }
      // Starting a recorder releases a held Bluetooth route. If a reply is
      // in flight, let its player drain before opening the hands-free mic.
      final ready =
          _callActive ||
          (_activeTurn != null &&
              defaultTargetPlatform == TargetPlatform.android) ||
          await _ensureMicStream(handsFree: true);
      if (!ready && !_callActive) {
        await _stopHandsFreeService();
        return;
      }
      _isHandsFree = true;
      _vad.resetAll();
      await _wakeLock.setEnabled(true);
      if (_activeTurn == null) _setIdleStatus();
      notifyListeners();
    } else {
      _isHandsFree = false;
      _callGeneration++;
      _callActive = false;
      _isAutoRecording = false;
      _utteranceChunks.clear();
      _vad.resetAll();
      _meterLevel = 0;
      final turn = _activeTurn;
      if (!_isManualRecording && _micActive) {
        // Stop capture immediately, but keep the current reply on its route.
        final stopping = _stopMicStream(
          keepBluetooth: turn?.voicePlayback ?? false,
        );
        turn?.stoppingCapture = stopping;
        await stopping;
      }
      await _wakeLock.setEnabled(false);
      await _stopHandsFreeService();
      if (_activeTurn == null) _setIdleStatus();
      notifyListeners();
    }
  }

  Future<void> _stopHandsFreeService() async {
    await handsFreeService?.stop();
    // A turn may still be waiting for the LLM or playing a paused reply.
    if (_activeTurn == null) await handsFreeService?.releaseFocus();
  }

  Future<void> onCallChanged(bool active) async {
    if ((!_isHandsFree && !_toggling) || active == _callActive) return;
    final generation = ++_callGeneration;
    _callActive = active;
    if (active) {
      _talkPressed = false;
      _utteranceId++;
      _utteranceChunks.clear();
      _isManualRecording = false;
      _isAutoRecording = false;
      _meterLevel = 0;
      _vad.resetAll();
      _setIdleStatus();
      await Future.wait([interrupt(), _stopMicStream()]);
      if (generation == _callGeneration) await handsFreeService?.releaseFocus();
    } else {
      // Let Telecom release the car audio route before reselecting the mic.
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (generation != _callGeneration || !_isHandsFree) return;
      await _resumeHandsFreeMic();
    }
    if (generation == _callGeneration && _isHandsFree) _setIdleStatus();
  }

  /// Send a typed text message (interrupts any active turn and speaks the LLM reply).
  Future<void> sendText(String rawText, {VoidCallback? onAccepted}) async {
    final text = rawText.trim();
    if (text.isEmpty || _callActive || _sendingDraft) return;
    // Guard setup synchronously, including two sends before the next frame.
    // Once accepted, another message may interrupt the reply as usual.
    _sendingDraft = true;
    notifyListeners();
    var accepted = false;
    try {
      await _runTurn(
        typedText: text,
        onAccepted: () {
          accepted = true;
          _sendingDraft = false;
          onAccepted?.call();
          notifyListeners();
        },
      );
    } finally {
      if (!accepted) {
        _sendingDraft = false;
        notifyListeners();
      }
    }
  }

  /// Barge-in: cancel in-flight STT/LLM/TTS requests, stop PCM playback immediately,
  /// and preserve what was spoken so far in the conversation history.
  Future<void> interrupt({bool resumeHandsFree = false}) async {
    final turn = _activeTurn;
    if (turn != null) {
      turn.cancelled = true;
      turn.cancelToken.cancel();
    }
    await _pcmPlayer.stop();
    if (turn != null && _activeTurn == turn) {
      _finishTurn(turn, interrupted: true);
      await _releaseAudio(turn);
    }
    if (resumeHandsFree && _isHandsFree && !_isManualRecording) {
      await _resumeHandsFreeMic();
      if (_activeTurn == null) _setIdleStatus();
    }
  }

  // Recorder cancellation can reset Android's mode after an await. A new
  // recording must wait for that reset before it configures its own route.
  Future<void> _releaseAudio([_ActiveTurn? turn]) async {
    while (_audioRelease != null) {
      await _audioRelease;
    }
    final release = _finishAudioRelease(turn);
    _audioRelease = release;
    try {
      await release;
    } finally {
      _audioRelease = null;
    }
  }

  Future<void> _finishAudioRelease(_ActiveTurn? turn) async {
    final stopping = turn?.stoppingCapture;
    if (stopping != null) await stopping;
    if (_activeTurn != null) return;
    if (_audioCapture.holdingBluetooth) await _audioCapture.releaseBluetooth();
    await _releaseIdleFocus();
  }

  Future<void> _releaseIdleFocus() async {
    if (!_isHandsFree &&
        !_micActive &&
        !_startingManualRecording &&
        _activeTurn == null) {
      await handsFreeService?.releaseFocus();
    }
  }

  /// Reset conversation history, summary, and visible chat log.
  Future<void> newConversation() async {
    await interrupt(resumeHandsFree: true);
    _history = [];
    _summary = '';
    _log.clear();
    _conversationId++;
    _setIdleStatus();
    notifyListeners();
  }

  Future<bool> _ensureMicStream({
    bool handsFree = false,
    bool requestFocus = true,
  }) async {
    while (_audioRelease != null) {
      await _audioRelease;
    }
    if (_callActive) return false;
    if (_micActive) return true;
    final generation = _callGeneration;
    try {
      final useVoiceComm = _settings.handsFreeBargeIn;
      if (requestFocus) {
        await _audioSession.ensureConfigured(voiceCommunication: useVoiceComm);
      }
      final permitted = await _audioCapture.hasPermission();
      if (!permitted) {
        _setStatus('Microphone permission denied.');
        return false;
      }
      if (generation != _callGeneration) return false;
      final stream = await _audioCapture.startPcmStream(
        sampleRate: AppConstants.sttSampleRate,
        handsFree: handsFree || _isHandsFree,
        voiceCommunication: useVoiceComm,
      );
      if (generation != _callGeneration) {
        await _audioCapture.stop();
        return false;
      }
      _micActive = true;
      _micSub = stream.listen(
        _onMicData,
        onError: (Object error) {
          _setStatus('Microphone error: $error');
        },
        onDone: _onMicStreamClosed,
      );
      return true;
    } catch (e) {
      _micActive = false;
      _setStatus('Microphone unavailable: $e');
      return false;
    }
  }

  void _onMicStreamClosed() {
    if (!_micActive) return;
    _micActive = false;
    _micSub = null;
    if (_isManualRecording) {
      _isManualRecording = false;
      _utteranceChunks.clear();
      _meterLevel = 0;
      notifyListeners();
    }
    // If the OS/emulator unexpectedly closed the stream while Hands-free is idle,
    // recover transparently (rate-limited so a broken audio driver cannot spin).
    final now = DateTime.now();
    final cooledDown =
        _lastMicRecoveryAt == null ||
        now.difference(_lastMicRecoveryAt!) >= const Duration(seconds: 2);
    final shouldListen =
        _isHandsFree &&
        (_settings.handsFreeBargeIn || _activeTurn == null) &&
        !_recoveringMic &&
        cooledDown;
    if (shouldListen) {
      _lastMicRecoveryAt = now;
      unawaited(_resumeHandsFreeMic());
    }
  }

  Future<void> _stopMicStream({bool keepBluetooth = false}) async {
    if (!_micActive && _micSub == null) return;
    _micActive = false;
    final sub = _micSub;
    _micSub = null;
    await sub?.cancel();
    try {
      await _audioCapture.stop(keepBluetooth: keepBluetooth);
    } catch (_) {
      // Ignore stop errors if recorder already stopped.
    }
  }

  Future<void> _resumeHandsFreeMic({bool requestFocus = true}) async {
    if (_callActive || _recoveringMic || !_isHandsFree || _isManualRecording) {
      return;
    }
    if (!_settings.handsFreeBargeIn && _activeTurn != null) return;
    _recoveringMic = true;
    try {
      _vad.resetAll();
      _zeroSilenceSeconds = 0;
      var ok = await _ensureMicStream(requestFocus: requestFocus);
      if (!ok && _isHandsFree && !_callActive) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (_isHandsFree &&
            (_settings.handsFreeBargeIn || _activeTurn == null)) {
          ok = await _ensureMicStream(requestFocus: requestFocus);
        }
      }
      if (!ok && _isHandsFree && !_callActive) {
        _isHandsFree = false;
        await _stopHandsFreeService();
        _meterLevel = 0;
        await _wakeLock.setEnabled(false);
        notifyListeners();
      }
    } finally {
      _recoveringMic = false;
    }
  }

  void _onMicData(Uint8List pcmBytes) {
    if (_callActive || pcmBytes.isEmpty) return;

    if (_isManualRecording) {
      _utteranceChunks.add(pcmBytes);
      final rms = VadDetector.computeRmsPcm16(pcmBytes);
      _meterLevel = VadDetector.rmsToMeterLevel(rms);
      notifyListeners();
      return;
    }

    if (!_isHandsFree) return;

    // In echo-safe half-duplex mode (default), ignore mic input while a turn is active.
    if (!_settings.handsFreeBargeIn &&
        (_activeTurn != null || _pcmPlayer.isPlaying)) {
      return;
    }

    // On some Android emulators (ranchu HAL), tearing down AudioTrack after a
    // reply can wedge an open AudioRecord stream into emitting pure digital zeros.
    // Real microphones always have a non-zero noise floor, so transparently reopen
    // the mic stream if sustained exact-zero silence is seen while idle.
    final rms = VadDetector.computeRmsPcm16(pcmBytes);
    if (!_isAutoRecording && !_pcmPlayer.isPlaying && !_recoveringMic) {
      if (rms == 0.0) {
        _zeroSilenceSeconds +=
            (pcmBytes.length ~/ 2) / AppConstants.sttSampleRate;
        final now = DateTime.now();
        final cooledDown =
            _lastMicRecoveryAt == null ||
            now.difference(_lastMicRecoveryAt!) >= const Duration(seconds: 10);
        if (_zeroSilenceSeconds >= 1.5 && cooledDown) {
          _zeroSilenceSeconds = 0;
          _lastMicRecoveryAt = now;
          unawaited(_recoverHandsFreeMic());
          return;
        }
      } else {
        _zeroSilenceSeconds = 0;
      }
    } else {
      _zeroSilenceSeconds = 0;
    }

    final result = _vad.processPcm16(
      pcmBytes,
      manualRecording: false,
      isBotPlaying: _pcmPlayer.isPlaying,
      hangoverSeconds: _settings.handsFreeHangoverSeconds,
    );

    if (result.startedSpeech) {
      // Hands-free onset detected: barge-in and seed utterance with 0.3s preroll.
      _utteranceId++;
      _isAutoRecording = true;
      _utteranceChunks.clear();
      if (result.prerollPcm != null && result.prerollPcm!.isNotEmpty) {
        _utteranceChunks.add(result.prerollPcm!);
      }
      _utteranceStartedAt = DateTime.now();
      unawaited(interrupt());
      _setStatus('Listening…');
    } else if (_isAutoRecording) {
      _utteranceChunks.add(pcmBytes);
    }

    if (result.endedSpeech) {
      final id = _utteranceId;
      final chunks = List<Uint8List>.of(_utteranceChunks);
      _isAutoRecording = false;
      _utteranceChunks.clear();
      _utteranceStartedAt = null;
      if (result.keepUtterance && chunks.isNotEmpty) {
        final wavBytes = encodeWavPcm16(
          chunks,
          sampleRate: AppConstants.sttSampleRate,
        );
        if (id == _utteranceId) {
          unawaited(_runTurn(wavBytes: wavBytes, releasedAt: DateTime.now()));
        }
      } else {
        _setIdleStatus();
      }
    }

    if (result.meterLevel != null) {
      _meterLevel = result.meterLevel!;
      notifyListeners();
    }
  }

  Future<void> _recoverHandsFreeMic() async {
    if (_callActive || _recoveringMic || !_isHandsFree) return;
    _recoveringMic = true;
    try {
      await _stopMicStream();
      if (_isHandsFree) {
        await _ensureMicStream();
      }
    } finally {
      _recoveringMic = false;
    }
  }

  // Android Auto can project media to a silent remote submix. Keep Bluetooth
  // replies on the same communication output as the completed recording.
  bool get _voicePlayback => defaultTargetPlatform == TargetPlatform.android
      ? _audioCapture.holdingBluetooth ||
            (_micActive && _audioCapture.usesCommunicationRoute)
      : _settings.handsFreeBargeIn;

  Future<void> _runTurn({
    Uint8List? wavBytes,
    DateTime? releasedAt,
    String? typedText,
    VoidCallback? onAccepted,
  }) async {
    if (_callActive) return;
    final generation = _callGeneration;
    await interrupt();
    // In echo-safe half-duplex mode, pause hands-free mic during the turn so
    // TTS loudspeaker audio cannot echo back into the microphone.
    if (_isHandsFree && !_settings.handsFreeBargeIn) {
      _meterLevel = 0;
      await _stopMicStream(keepBluetooth: true);
    }

    // A call can arrive while the player or microphone is stopping.
    // Avoid taking focus back from Telecom during turn setup.
    if (_callActive || generation != _callGeneration) {
      if (_activeTurn == null) await _releaseAudio();
      return;
    }

    // Standalone media acquires fresh focus at the first audio packet.
    if (defaultTargetPlatform != TargetPlatform.android ||
        _micActive ||
        _audioCapture.holdingBluetooth) {
      try {
        await _audioSession.ensureConfigured(
          voiceCommunication: _voicePlayback,
        );
      } catch (_) {
        // Preserve an active capture session if reconfiguration is unavailable.
      }
    }

    if (_callActive || generation != _callGeneration) {
      if (_activeTurn == null) await _releaseAudio();
      return;
    }
    final cancelToken = CancelToken();
    final stopwatch = Stopwatch()..start();
    final turn = _ActiveTurn(
      cancelToken: cancelToken,
      summaryAtStart: _summary,
      startedAt: stopwatch,
      voicePlayback: _voicePlayback,
      userContent: typedText ?? '',
      recordedBytes: wavBytes?.length,
      releasedAt: releasedAt,
    );
    _activeTurn = turn;

    if (typedText != null && typedText.isNotEmpty) {
      turn.userEntryId = _appendEntry(ChatRole.user, typedText);
      onAccepted?.call();
    }
    _setStatus('Thinking…');

    var timings = const TurnTimings();
    TokenUsage? usage;

    try {
      var text = typedText ?? '';
      String? detectedLanguage;

      // 1. Speech-to-Text (for voice turns)
      if (wavBytes != null) {
        try {
          final sttResult = await _sttService.transcribe(
            audioBytes: wavBytes,
            settings: _settings,
            cancelToken: cancelToken,
          );
          if (turn.cancelled || _activeTurn != turn) return;

          final sttSec = _round2(stopwatch.elapsedMilliseconds / 1000.0);
          timings = timings.copyWith(sttSeconds: sttSec);
          text = sttResult.text;
          detectedLanguage = sttResult.language;

          final kb = (wavBytes.length / 1024.0).round();
          final afterRelease = releasedAt == null
              ? ''
              : ', ${(DateTime.now().difference(releasedAt).inMilliseconds / 1000.0).toStringAsFixed(2)}s after release';
          final meta =
              'STT ${sttSec.toStringAsFixed(2)}s · ${detectedLanguage ?? '?'} · sent $kb kB wav$afterRelease';
          turn.userEntryId = _appendEntry(
            ChatRole.user,
            text.isEmpty ? '(nothing heard)' : text,
            meta: meta,
          );
          if (text.isEmpty) {
            turn.userContent = '';
            _finishTurn(turn, interrupted: false);
            _setIdleStatus();
            return;
          }
        } on CancelledException {
          return;
        } catch (e) {
          if (turn.cancelled || _activeTurn != turn) return;
          _appendError('stt', e.toString());
          _finishTurn(turn, interrupted: false);
          _setIdleStatus();
          return;
        }
      }

      // Ensure we have a valid LLM model (auto-discover from /models if blank).
      if (_settings.llmModel.trim().isEmpty) {
        await refreshLlmModels(silent: true);
        if (turn.cancelled || _activeTurn != turn) return;
      }

      // 2. Language detection & prompt construction (prefix-cache stable)
      final replyIn = replyLanguage(text, detected: detectedLanguage);
      final ttsLanguage = ttsLanguageFor(replyIn);
      final llmUserContent = buildUserMessage(text, replyIn);
      turn.userContent = llmUserContent;

      final systemContent = buildSystemMessage(
        _settings.systemPrompt,
        _summary,
      );
      final messages = <LlmMessage>[
        LlmMessage(role: ChatRole.system, content: systemContent),
        ..._history,
        LlmMessage(role: ChatRole.user, content: llmUserContent),
      ];

      // Resolve reference audio once per turn if in voice-reference mode.
      String? resolvedRefAudio;
      if (_settings.voiceMode == VoiceMode.voiceReference) {
        resolvedRefAudio = await _settings.resolveRefAudio();
      }

      // 3. Concurrent LLM streaming -> Sentence Chunker -> Sequential TTS worker
      final chunkQueue = _AsyncChunkQueue();
      final ttsDone = _runTtsWorker(
        turn: turn,
        chunks: chunkQueue,
        language: ttsLanguage,
        resolvedRefAudio: resolvedRefAudio,
        onFirstAudio: () {
          if (timings.firstAudioSeconds == null) {
            timings = timings.copyWith(
              firstAudioSeconds: _round2(
                stopwatch.elapsedMilliseconds / 1000.0,
              ),
            );
          }
        },
      );

      final chunker = TextChunker();
      try {
        await for (final event in _llmService.streamChat(
          messages: messages,
          settings: _settings,
          cancelToken: cancelToken,
        )) {
          if (turn.cancelled || _activeTurn != turn) break;
          if (event is LlmTextDelta) {
            if (turn.reply.isEmpty) {
              timings = timings.copyWith(
                llmFirstTokenSeconds: _round2(
                  stopwatch.elapsedMilliseconds / 1000.0,
                ),
              );
            }
            turn.reply += event.delta;
            if (turn.botEntryId == null) {
              turn.botEntryId = _appendEntry(ChatRole.assistant, turn.reply);
            } else {
              _updateEntry(turn.botEntryId!, text: turn.reply);
            }
            for (final chunk in chunker.feed(event.delta)) {
              chunkQueue.add(chunk);
            }
          } else if (event is LlmUsageEvent) {
            usage = event.usage;
          }
        }
        if (!turn.cancelled && _activeTurn == turn) {
          for (final chunk in chunker.feed('', isFinal: true)) {
            chunkQueue.add(chunk);
          }
        }
      } on CancelledException {
        // Barge-in cancellation; clean up below.
      } catch (e) {
        if (!turn.cancelled && _activeTurn == turn) {
          _appendError('llm', e.toString());
        }
      } finally {
        timings = timings.copyWith(
          llmDoneSeconds: _round2(stopwatch.elapsedMilliseconds / 1000.0),
        );
        chunkQueue.close();
      }

      await ttsDone;
      if (turn.cancelled || _activeTurn != turn) return;

      await _pcmPlayer.finishStream();
      if (turn.cancelled || _activeTurn != turn) return;

      // 4. Finalize metrics & compaction check
      if (turn.botEntryId != null) {
        final tokensCaption = usage == null
            ? ''
            : ' · prompt ${usage.promptTokens} tokens, ${usage.cachedTokens ?? '?'} cached';
        final kb = (turn.audioBytes / 1024.0).round();
        final meta =
            'first token ${_fmtSec(timings.llmFirstTokenSeconds)}s · '
            'first audio ${_fmtSec(timings.firstAudioSeconds)}s · '
            'LLM done ${_fmtSec(timings.llmDoneSeconds)}s · '
            'pcm $kb kB$tokensCaption';
        _updateEntry(turn.botEntryId!, meta: meta);
      }

      turn.shouldCompact =
          estimateContextSize(messages, turn.reply, usage) >=
          _settings.contextTokens;
      _finishTurn(turn, interrupted: false);
      _setIdleStatus();
    } on CancelledException {
      return;
    } catch (e) {
      if (!turn.cancelled && _activeTurn == turn) {
        _setStatus('Error: $e');
        await interrupt(resumeHandsFree: !_micActive);
      }
    } finally {
      if (!turn.cancelled) await _releaseAudio(turn);
      // Also start a hands-free mic requested during a push-to-talk reply.
      if (_isHandsFree &&
          !_micActive &&
          !_callActive &&
          !turn.cancelled &&
          _activeTurn == null &&
          !_isManualRecording) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (_isHandsFree &&
            !_micActive &&
            !_callActive &&
            _activeTurn == null &&
            !_isManualRecording) {
          await _resumeHandsFreeMic();
          if (_isHandsFree && _activeTurn == null) {
            _setIdleStatus();
          }
        }
      }
    }
  }

  Future<void> _runTtsWorker({
    required _ActiveTurn turn,
    required _AsyncChunkQueue chunks,
    required String language,
    required String? resolvedRefAudio,
    required VoidCallback onFirstAudio,
  }) async {
    var failed = false;
    var index = 0;

    while (true) {
      final chunk = await chunks.next();
      if (chunk == null) break;
      if (failed || turn.cancelled || _activeTurn != turn) continue;

      try {
        await for (final audio in _ttsService.streamSpeech(
          text: chunk,
          language: language,
          settings: _settings,
          cancelToken: turn.cancelToken,
          resolvedRefAudio: resolvedRefAudio,
        )) {
          if (turn.cancelled || _activeTurn != turn) return;
          if (turn.audioBytes == 0 &&
              defaultTargetPlatform == TargetPlatform.android &&
              !_micActive &&
              !turn.voicePlayback) {
            await _audioSession.ensureConfigured(renewFocus: true);
            if (turn.cancelled || _activeTurn != turn) return;
          }
          onFirstAudio();
          turn.audioBytes += audio.pcmBytes.length;
          _setStatus('Speaking · chunk ${index + 1}');
          await _pcmPlayer.enqueue(
            audio.pcmBytes,
            sampleRate: audio.sampleRate,
            voiceCommunication: turn.voicePlayback,
          );
        }
        index++;
      } on CancelledException {
        return;
      } catch (e) {
        failed = true;
        if (!turn.cancelled && _activeTurn == turn) {
          _appendError('tts', e.toString());
        }
      }
    }
  }

  void _finishTurn(_ActiveTurn turn, {required bool interrupted}) {
    if (turn.finished) return;
    turn.finished = true;
    if (_activeTurn == turn) {
      _activeTurn = null;
    }

    if (turn.userContent.isNotEmpty) {
      _history = [
        ..._history,
        LlmMessage(role: ChatRole.user, content: turn.userContent),
      ];
    }
    if (turn.reply.isNotEmpty) {
      _history = [
        ..._history,
        LlmMessage(
          role: ChatRole.assistant,
          content: turn.reply + (interrupted ? ' …' : ''),
        ),
      ];
    }
    if (interrupted && turn.botEntryId != null) {
      final existing = _findEntry(turn.botEntryId!);
      if (existing != null) {
        _updateEntry(
          turn.botEntryId!,
          meta: '${existing.meta} (interrupted)'.trimLeft(),
        );
      }
    }

    if (turn.shouldCompact && turn.summaryAtStart == _summary) {
      unawaited(_compactInBackground());
    }
    notifyListeners();
  }

  Future<void> _compactInBackground() async {
    if (_compacting) return;
    final pastSnapshot = List<LlmMessage>.of(_history);
    final keep = keptMessageCount(pastSnapshot);
    if (keep == pastSnapshot.length) return;

    _compacting = true;
    notifyListeners();
    final sentCount = pastSnapshot.length;
    final convId = _conversationId;
    // In echo-safe half-duplex mode, pause hands-free mic during the turn so
    // TTS loudspeaker audio cannot echo back into the microphone.
    if (_isHandsFree && !_settings.handsFreeBargeIn) {
      _meterLevel = 0;
      await _stopMicStream();
    }

    final cancelToken = CancelToken();

    try {
      final systemContent = buildSystemMessage(
        _settings.systemPrompt,
        _summary,
      );
      final messages = <LlmMessage>[
        LlmMessage(role: ChatRole.system, content: systemContent),
        ...pastSnapshot,
      ];
      final newSummary = await _llmService.summarize(
        messages: messages,
        settings: _settings,
        cancelToken: cancelToken,
      );
      if (convId == _conversationId) {
        _summary = newSummary;
        final dropCount = (sentCount - keep).clamp(0, _history.length);
        _history = _history.sublist(dropCount);
      }
    } catch (e) {
      if (convId == _conversationId) {
        _setStatus('Compaction failed: $e');
      }
    } finally {
      _compacting = false;
      notifyListeners();
    }
  }

  String _appendEntry(ChatRole role, String text, {String meta = ''}) {
    final id = 'e_${++_entryCounter}';
    _log.add(ChatLogEntry(id: id, role: role, text: text, meta: meta));
    notifyListeners();
    return id;
  }

  void _appendError(String stage, String message) {
    final id = 'e_${++_entryCounter}';
    _log.add(
      ChatLogEntry(
        id: id,
        role: ChatRole.system,
        text: '$stage error: $message',
        isError: true,
      ),
    );
    notifyListeners();
  }

  ChatLogEntry? _findEntry(String id) {
    for (final entry in _log) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  void _updateEntry(String id, {String? text, String? meta}) {
    final idx = _log.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _log[idx] = _log[idx].copyWith(text: text, meta: meta);
    notifyListeners();
  }

  void _setStatus(String text) {
    if (_statusText == text) return;
    _statusText = text;
    notifyListeners();
  }

  void _setIdleStatus() {
    _setStatus(
      _callActive
          ? 'Hands-free paused for phone call'
          : _isHandsFree
          ? 'Hands-free: listening for speech'
          : '',
    );
  }

  static double _round2(double value) => (value * 100).roundToDouble() / 100.0;

  static String _fmtSec(double? value) =>
      value == null ? '-' : value.toStringAsFixed(2);

  @override
  void dispose() {
    unawaited(_focus?.cancel());
    if (_isHandsFree) unawaited(handsFreeService?.stop());
    unawaited(handsFreeService?.releaseFocus());
    _activeTurn?.cancelToken.cancel();
    unawaited(_stopMicStream());
    unawaited(_wakeLock.setEnabled(false));
    unawaited(_audioCapture.dispose());
    unawaited(_pcmPlayer.dispose());
    super.dispose();
  }
}

/// Simple unbounded async FIFO queue connecting LLM sentence chunks to the sequential TTS worker.
class _AsyncChunkQueue {
  final Queue<String> _items = Queue<String>();
  final Queue<Completer<String?>> _waiters = Queue<Completer<String?>>();
  bool _closed = false;

  void add(String item) {
    if (_closed) return;
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete(item);
    } else {
      _items.addLast(item);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    while (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete(null);
    }
  }

  Future<String?> next() {
    if (_items.isNotEmpty) return Future.value(_items.removeFirst());
    if (_closed) return Future.value(null);
    final completer = Completer<String?>();
    _waiters.addLast(completer);
    return completer.future;
  }
}
