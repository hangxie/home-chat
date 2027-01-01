import 'dart:async';
import 'dart:collection';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/services.dart';

import '../core/constants.dart';

/// Abstraction for gapless low-latency streaming 16-bit LE mono PCM playback.
abstract class PcmPlayback {
  bool get isPlaying;
  Future<void> setPaused(bool paused);
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = AppConstants.ttsSampleRate,
    bool voiceCommunication = false,
  });
  Future<void> finishStream();
  Future<void> stop();
  Future<void> dispose();
}

/// Native MethodChannel backend for Android (`AudioTrack`) and iOS (`AVAudioEngine`).
abstract class PcmSoundBackend {
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required bool voiceCommunication,
  });
  void setOnDrainedCallback(VoidCallback? callback);
  Future<void> setPaused(bool paused);
  Future<void> feed(Uint8List pcmBytes);
  Future<void> release();
}

class NativePcmSoundBackend implements PcmSoundBackend {
  static const MethodChannel _channel = MethodChannel(
    'com.xiehang.home_chat/pcm_player',
  );

  VoidCallback? _onDrained;

  @override
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required bool voiceCommunication,
  }) async {
    await _channel.invokeMethod<bool>('setup', {
      'sample_rate': sampleRate,
      'num_channels': channelCount,
      'voice_communication': voiceCommunication,
    });
  }

  @override
  void setOnDrainedCallback(VoidCallback? callback) {
    _onDrained = callback;
    _channel.setMethodCallHandler(callback == null ? null : _handleCall);
  }

  Future<dynamic> _handleCall(MethodCall call) async {
    if (call.method == 'onDrained') {
      _onDrained?.call();
    }
  }

  @override
  Future<void> setPaused(bool paused) =>
      _channel.invokeMethod<void>('pause', paused);

  @override
  Future<void> feed(Uint8List pcmBytes) async {
    await _channel.invokeMethod<bool>('feed', {'buffer': pcmBytes});
  }

  @override
  Future<void> release() async {
    await _channel.invokeMethod<bool>('release');
  }
}

/// Real-time 24 kHz 16-bit mono PCM audio player backed by our native
/// Android `AudioTrack` (`USAGE_VOICE_COMMUNICATION` / `USAGE_MEDIA`) and
/// iOS `AVAudioEngine` (`AVAudioPlayerNode`) player channel.
class FlutterPcmAudioPlayer implements PcmPlayback {
  FlutterPcmAudioPlayer({
    PcmSoundBackend? backend,
    this._hardwareTailBuffer = const Duration(milliseconds: 120),
  }) : _backend = backend ?? NativePcmSoundBackend();

  final PcmSoundBackend _backend;
  final Duration _hardwareTailBuffer;

  final Queue<Uint8List> _queue = Queue<Uint8List>();
  int? _carryByte;
  bool _initialized = false;
  int _sampleRate = AppConstants.ttsSampleRate;
  bool _voiceCommunication = false;
  bool _isPlaying = false;
  bool _feeding = false;
  bool _streamFinished = false;
  bool _nativeDrained = true;
  int _generation = 0;
  DateTime? _playbackEndsAt;
  Completer<void>? _drainCompleter;
  Timer? _fallbackDrainTimer;
  Completer<void>? _resume;
  DateTime? _pausedAt;

  @override
  Future<void> setPaused(bool paused) async {
    if (!_initialized || paused == (_resume != null)) return;
    if (paused) {
      _resume = Completer<void>();
      _pausedAt = DateTime.now();
      _fallbackDrainTimer?.cancel();
    } else {
      if (_playbackEndsAt != null) {
        _playbackEndsAt = _playbackEndsAt!.add(
          DateTime.now().difference(_pausedAt!),
        );
      }
      _resume!.complete();
      _resume = null;
      _pausedAt = null;
      _scheduleDrainTimeout();
    }
    await _backend.setPaused(paused);
  }

  void _scheduleDrainTimeout() {
    if (_resume != null || _drainCompleter == null) return;
    final now = DateTime.now();
    final remaining = _playbackEndsAt != null && _playbackEndsAt!.isAfter(now)
        ? _playbackEndsAt!.difference(now)
        : Duration.zero;
    _fallbackDrainTimer?.cancel();
    _fallbackDrainTimer = Timer(
      remaining + const Duration(milliseconds: 350),
      _completeDrain,
    );
  }

  // Feed roughly 200 ms of audio per native feed call (~9600 bytes at 24 kHz).
  static const int _chunkTargetMs = 200;

  @override
  bool get isPlaying => _isPlaying;

  Future<void> _ensureInitialized(
    int sampleRate,
    bool voiceCommunication,
  ) async {
    if (_initialized &&
        _sampleRate == sampleRate &&
        _voiceCommunication == voiceCommunication) {
      return;
    }
    if (_initialized) {
      await _releaseNative();
    }
    _backend.setOnDrainedCallback(_onNativeDrained);
    await _backend.setup(
      sampleRate: sampleRate,
      channelCount: 1,
      voiceCommunication: voiceCommunication,
    );
    _sampleRate = sampleRate;
    _voiceCommunication = voiceCommunication;
    _initialized = true;
  }

  @override
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = AppConstants.ttsSampleRate,
    bool voiceCommunication = false,
  }) async {
    if (pcmBytes.isEmpty) return;
    _streamFinished = false;
    _fallbackDrainTimer?.cancel();
    _fallbackDrainTimer = null;
    final generation = _generation;
    await _ensureInitialized(sampleRate, voiceCommunication);
    if (generation != _generation) {
      await _releaseNative();
      return;
    }

    // Align to 2-byte 16-bit PCM sample boundary across arbitrary SSE chunk splits.
    Uint8List aligned;
    if (_carryByte != null) {
      aligned = Uint8List(pcmBytes.length + 1);
      aligned[0] = _carryByte!;
      aligned.setRange(1, aligned.length, pcmBytes);
      _carryByte = null;
    } else {
      aligned = pcmBytes;
    }

    if (aligned.length.isOdd) {
      _carryByte = aligned[aligned.length - 1];
      aligned = aligned.sublist(0, aligned.length - 1);
    }
    if (aligned.isEmpty) return;

    _queue.addLast(aligned);
    _isPlaying = true;
    await _pump();
  }

  @override
  Future<void> finishStream() async {
    final gen = _generation;
    _streamFinished = true;
    if (_queue.isNotEmpty) {
      await _pump();
    }
    if (gen != _generation || (!_isPlaying && _queue.isEmpty)) return;

    if (!_nativeDrained) {
      _drainCompleter ??= Completer<void>();
      _scheduleDrainTimeout();
      await _drainCompleter!.future;
      _fallbackDrainTimer?.cancel();
      _fallbackDrainTimer = null;
    }

    if (_resume != null) await _resume!.future;
    if (gen != _generation || !_streamFinished) return;

    if (_hardwareTailBuffer > Duration.zero) {
      await Future<void>.delayed(_hardwareTailBuffer);
    }
    if (_resume != null) await _resume!.future;
    if (gen != _generation || !_streamFinished) return;

    _isPlaying = false;
    _playbackEndsAt = null;
    await _releaseNative();
  }

  void _onNativeDrained() {
    if (!_initialized) return;
    _nativeDrained = true;
    if (_queue.isNotEmpty) {
      unawaited(_pump());
      return;
    }
    if (_streamFinished && !_feeding) {
      _completeDrain();
    }
  }

  Future<void> _pump() async {
    if (_feeding || !_initialized) return;
    _feeding = true;
    try {
      while (_initialized && _queue.isNotEmpty) {
        final targetBytes = ((_sampleRate * 2 * _chunkTargetMs) ~/ 1000) & ~1;
        final builder = BytesBuilder(copy: false);
        while (_queue.isNotEmpty && builder.length < targetBytes) {
          builder.add(_queue.removeFirst());
        }
        final bytes = builder.takeBytes();
        if (bytes.isEmpty) continue;

        final frames = bytes.length ~/ 2;
        final now = _pausedAt ?? DateTime.now();
        final base = (_playbackEndsAt != null && _playbackEndsAt!.isAfter(now))
            ? _playbackEndsAt!
            : now;
        _playbackEndsAt = base.add(
          Duration(microseconds: (frames * 1000000) ~/ _sampleRate),
        );

        _nativeDrained = false;
        await _backend.feed(Uint8List.fromList(bytes));
      }
    } finally {
      _feeding = false;
      if (_nativeDrained && _streamFinished && _queue.isEmpty) {
        _completeDrain();
      }
    }
  }

  @override
  Future<void> stop() async {
    _generation++;
    _resume?.complete();
    _resume = null;
    _pausedAt = null;
    _fallbackDrainTimer?.cancel();
    _fallbackDrainTimer = null;
    _queue.clear();
    _carryByte = null;
    _isPlaying = false;
    _streamFinished = true;
    _nativeDrained = true;
    _playbackEndsAt = null;
    _completeDrain();
    await _releaseNative();
  }

  @override
  Future<void> dispose() => stop();

  Future<void> _releaseNative() async {
    if (!_initialized) return;
    _initialized = false;
    _backend.setOnDrainedCallback(null);
    try {
      await _backend.release();
    } catch (_) {
      // Ignore release errors when native player is already torn down.
    }
  }

  void _completeDrain() {
    final completer = _drainCompleter;
    _drainCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}
