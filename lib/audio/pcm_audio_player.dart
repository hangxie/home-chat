import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';

import '../core/constants.dart';

/// Abstraction for gapless low-latency streaming 16-bit LE mono PCM playback.
abstract class PcmPlayback {
  bool get isPlaying;
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = AppConstants.ttsSampleRate,
  });
  Future<void> finishStream();
  Future<void> stop();
  Future<void> dispose();
}

/// Low-level wrapper over `FlutterPcmSound` static methods so playback logic is unit-testable.
abstract class PcmSoundBackend {
  Future<void> setLogLevel(LogLevel level);
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required IosAudioCategory iosAudioCategory,
  });
  Future<void> setFeedThreshold(int threshold);
  void setFeedCallback(void Function(int remainingFrames)? callback);
  Future<void> feed(PcmArrayInt16 buffer);
  Future<void> release();
}

class NativePcmSoundBackend implements PcmSoundBackend {
  @override
  Future<void> setLogLevel(LogLevel level) =>
      FlutterPcmSound.setLogLevel(level);

  @override
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required IosAudioCategory iosAudioCategory,
  }) => FlutterPcmSound.setup(
    sampleRate: sampleRate,
    channelCount: channelCount,
    iosAudioCategory: iosAudioCategory,
  );

  @override
  Future<void> setFeedThreshold(int threshold) =>
      FlutterPcmSound.setFeedThreshold(threshold);

  @override
  void setFeedCallback(void Function(int remainingFrames)? callback) =>
      FlutterPcmSound.setFeedCallback(callback);

  @override
  Future<void> feed(PcmArrayInt16 buffer) => FlutterPcmSound.feed(buffer);

  @override
  Future<void> release() => FlutterPcmSound.release();
}

/// Real-time 24 kHz 16-bit mono PCM audio player backed by `flutter_pcm_sound`.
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
  bool _isPlaying = false;
  bool _feeding = false;
  bool _streamFinished = false;
  bool _nativeDrained = true;
  int _generation = 0;
  DateTime? _playbackEndsAt;
  Completer<void>? _drainCompleter;
  Timer? _fallbackDrainTimer;

  // Feed roughly 200 ms of audio per native feed call (~9600 bytes at 24 kHz).
  static const int _chunkTargetMs = 200;

  @override
  bool get isPlaying => _isPlaying;

  Future<void> _ensureInitialized(int sampleRate) async {
    if (_initialized && _sampleRate == sampleRate) return;
    if (_initialized) {
      await _releaseNative();
    }
    await _backend.setLogLevel(LogLevel.none);
    await _backend.setup(
      sampleRate: sampleRate,
      channelCount: 1,
      iosAudioCategory: IosAudioCategory.playAndRecord,
    );
    await _backend.setFeedThreshold(sampleRate ~/ 5);
    _backend.setFeedCallback(_onFeed);
    _sampleRate = sampleRate;
    _initialized = true;
  }

  @override
  Future<void> enqueue(
    Uint8List pcmBytes, {
    int sampleRate = AppConstants.ttsSampleRate,
  }) async {
    if (pcmBytes.isEmpty) return;
    _streamFinished = false;
    _fallbackDrainTimer?.cancel();
    _fallbackDrainTimer = null;
    await _ensureInitialized(sampleRate);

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
      // Guard against missed zero-frame callbacks on any platform audio HAL.
      final now = DateTime.now();
      final remaining = _playbackEndsAt != null && _playbackEndsAt!.isAfter(now)
          ? _playbackEndsAt!.difference(now)
          : Duration.zero;
      _fallbackDrainTimer?.cancel();
      _fallbackDrainTimer = Timer(
        remaining + const Duration(milliseconds: 350),
        _completeDrain,
      );
      await _drainCompleter!.future;
      _fallbackDrainTimer?.cancel();
      _fallbackDrainTimer = null;
    }

    if (gen != _generation || !_streamFinished) return;

    // Allow the OS hardware AudioTrack/AVAudioEngine buffer to finish playing out
    // the final samples before releasing the track so AudioTrack doesn't underrun.
    if (_hardwareTailBuffer > Duration.zero) {
      await Future<void>.delayed(_hardwareTailBuffer);
    }
    if (gen != _generation || !_streamFinished) return;

    _isPlaying = false;
    _playbackEndsAt = null;
    await _releaseNative();
  }

  void _onFeed(int remainingFrames) {
    if (!_initialized) return;
    if (remainingFrames == 0) {
      _nativeDrained = true;
    }
    if (_queue.isNotEmpty) {
      unawaited(_pump());
      return;
    }
    if (remainingFrames == 0 && _streamFinished && !_feeding) {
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
        final now = DateTime.now();
        final base = (_playbackEndsAt != null && _playbackEndsAt!.isAfter(now))
            ? _playbackEndsAt!
            : now;
        _playbackEndsAt = base.add(
          Duration(microseconds: (frames * 1000000) ~/ _sampleRate),
        );

        _nativeDrained = false;
        // Guarantee a fresh ByteBuffer starting at offset 0 for FlutterPcmSound.feed().
        final exact = Uint8List.fromList(bytes);
        await _backend.feed(PcmArrayInt16(bytes: exact.buffer.asByteData()));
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
    _backend.setFeedCallback(null);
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
