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

/// Real-time 24 kHz 16-bit mono PCM audio player backed by `flutter_pcm_sound`.
class FlutterPcmAudioPlayer implements PcmPlayback {
  final Queue<Uint8List> _queue = Queue<Uint8List>();
  int? _carryByte;
  bool _initialized = false;
  int _sampleRate = AppConstants.ttsSampleRate;
  bool _isPlaying = false;
  bool _feeding = false;
  bool _streamFinished = false;
  Completer<void>? _drainCompleter;

  // Feed roughly 200 ms of audio per native feed call (~9600 bytes at 24 kHz).
  static const int _chunkTargetMs = 200;

  @override
  bool get isPlaying => _isPlaying;

  Future<void> _ensureInitialized(int sampleRate) async {
    if (_initialized && _sampleRate == sampleRate) return;
    if (_initialized) {
      await FlutterPcmSound.release();
      _initialized = false;
    }
    await FlutterPcmSound.setLogLevel(LogLevel.none);
    await FlutterPcmSound.setup(
      sampleRate: sampleRate,
      channelCount: 1,
      iosAudioCategory: IosAudioCategory.playAndRecord,
    );
    await FlutterPcmSound.setFeedThreshold(sampleRate ~/ 5);
    FlutterPcmSound.setFeedCallback(_onFeed);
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
    _streamFinished = true;
    if (_queue.isNotEmpty) {
      await _pump();
    }
    if (!_isPlaying && _queue.isEmpty) return;
    _drainCompleter ??= Completer<void>();
    await _drainCompleter!.future;
  }

  void _onFeed(int remainingFrames) {
    if (!_initialized) return;
    if (_queue.isNotEmpty) {
      unawaited(_pump());
      return;
    }
    if (remainingFrames == 0 && _streamFinished && !_feeding) {
      _isPlaying = false;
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

        // Guarantee a fresh ByteBuffer starting at offset 0 for FlutterPcmSound.feed().
        final exact = Uint8List.fromList(bytes);
        await FlutterPcmSound.feed(
          PcmArrayInt16(bytes: exact.buffer.asByteData()),
        );
      }
    } finally {
      _feeding = false;
    }
  }

  @override
  Future<void> stop() async {
    _queue.clear();
    _carryByte = null;
    _isPlaying = false;
    _streamFinished = true;
    _completeDrain();
    if (_initialized) {
      _initialized = false;
      FlutterPcmSound.setFeedCallback(null);
      try {
        await FlutterPcmSound.release();
      } catch (_) {
        // Ignore release errors when native player is already torn down.
      }
    }
  }

  @override
  Future<void> dispose() => stop();

  void _completeDrain() {
    final completer = _drainCompleter;
    _drainCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}
