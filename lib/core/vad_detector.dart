import 'dart:math' as math;
import 'dart:typed_data';

/// Configuration parameters matching `chat.html`'s hands-free VAD.
class VadConfig {
  const VadConfig({
    this.sampleRate = 16000,
    this.prerollSeconds = 0.3,
    this.onsetSeconds = 0.15,
    this.onsetPlayingSeconds = 0.35,
    this.ratio = 3.0,
    this.ratioPlaying = 6.0,
    this.keepRatio = 1.5,
    this.minLevel = 0.01,
    this.hangoverSeconds = 1.5,
    this.minSpeechSeconds = 0.3,
    this.maxUtteranceSeconds = 30.0,
    this.floorUpSeconds = 3.0,
    this.floorDownSeconds = 0.3,
    this.initialFloor = 0.005,
    this.minFloor = 0.001,
    this.meterIntervalSeconds = 0.05,
  });

  final int sampleRate;
  final double prerollSeconds;
  final double onsetSeconds;
  final double onsetPlayingSeconds;
  final double ratio;
  final double ratioPlaying;
  final double keepRatio;
  final double minLevel;
  final double hangoverSeconds;
  final double minSpeechSeconds;
  final double maxUtteranceSeconds;
  final double floorUpSeconds;
  final double floorDownSeconds;
  final double initialFloor;
  final double minFloor;
  final double meterIntervalSeconds;
}

/// Output of feeding one PCM chunk into [VadDetector].
class VadResult {
  const VadResult({
    this.startedSpeech = false,
    this.prerollPcm,
    this.endedSpeech = false,
    this.keepUtterance = false,
    this.meterLevel,
    this.isAutoRecording = false,
  });

  final bool startedSpeech;
  final Uint8List? prerollPcm;
  final bool endedSpeech;
  final bool keepUtterance;

  /// Normalized audio level in [0.0, 1.0] (mapped from -60 dBFS to -10 dBFS),
  /// emitted every ~50ms for the level meter bar.
  final double? meterLevel;
  final bool isAutoRecording;
}

/// Adaptive energy-based Voice Activity Detector with a 0.3s circular preroll buffer.
///
/// Direct port of `detect()` in `chat.html`.
class VadDetector {
  VadDetector({this.config = const VadConfig()})
    : _floor = config.initialFloor,
      _prerollCapacityBytes =
          (config.sampleRate * 2 * config.prerollSeconds).round() & ~1 {
    _prerollRing = Uint8List(_prerollCapacityBytes);
  }

  final VadConfig config;

  double _floor;
  double _above = 0;
  double _silence = 0;
  double _voiced = 0;
  double _length = 0;
  bool _autoRecording = false;
  double _elapsedSeconds = 0;
  double _meterAt = 0;
  double _peak = 0;

  final int _prerollCapacityBytes;
  late final Uint8List _prerollRing;
  int _prerollWritePos = 0;
  int _prerollFilled = 0;

  bool get isAutoRecording => _autoRecording;
  double get noiseFloor => _floor;

  /// Reset utterance tracking (e.g. when switching to manual push-to-talk or turning off hands-free).
  void resetUtterance() {
    _autoRecording = false;
    _above = 0;
    _silence = 0;
    _voiced = 0;
    _length = 0;
  }

  /// Reset all internal state including the preroll ring buffer.
  void resetAll() {
    resetUtterance();
    _floor = config.initialFloor;
    _elapsedSeconds = 0;
    _meterAt = 0;
    _peak = 0;
    _prerollWritePos = 0;
    _prerollFilled = 0;
  }

  /// Feed a chunk of 16-bit little-endian mono PCM bytes.
  ///
  /// [manualRecording] indicates push-to-talk is currently active.
  /// [isBotPlaying] raises onset duration & ratio threshold so speaker bleed does not barge in.
  VadResult processPcm16(
    Uint8List pcmBytes, {
    required bool manualRecording,
    required bool isBotPlaying,
    double? hangoverSeconds,
  }) {
    final sampleCount = pcmBytes.length ~/ 2;
    if (sampleCount == 0) {
      return VadResult(isAutoRecording: _autoRecording);
    }

    final dt = sampleCount / config.sampleRate;
    _elapsedSeconds += dt;

    final rms = computeRmsPcm16(pcmBytes);
    final threshold = math.max(
      config.minLevel,
      _floor * (isBotPlaying ? config.ratioPlaying : config.ratio),
    );

    var startedSpeech = false;
    Uint8List? prerollPcm;
    var endedSpeech = false;
    var keepUtterance = false;

    final recording = manualRecording || _autoRecording;

    if (!recording) {
      // Keep preroll ring updated while listening.
      _pushPreroll(pcmBytes);

      if (rms > threshold) {
        _above += dt;
      } else {
        _above = 0;
        final tau = rms < _floor
            ? config.floorDownSeconds
            : config.floorUpSeconds;
        _floor += (rms - _floor) * math.min(1.0, dt / tau);
        if (_floor < config.minFloor) _floor = config.minFloor;
      }

      final onsetTarget = isBotPlaying
          ? config.onsetPlayingSeconds
          : config.onsetSeconds;
      if (_above >= onsetTarget) {
        final voiced = _above;
        _autoRecording = true;
        _above = 0;
        _silence = 0;
        _voiced = voiced;
        _length = voiced;
        startedSpeech = true;
        prerollPcm = _drainPreroll();
      }
    } else if (_autoRecording) {
      final keepThreshold = math.max(
        config.minLevel * 0.5,
        _floor * config.keepRatio,
      );
      if (rms > keepThreshold) {
        _silence = 0;
        _voiced += dt;
      } else {
        _silence += dt;
      }
      _length += dt;

      final effectiveHangover = hangoverSeconds ?? config.hangoverSeconds;
      if (_silence >= effectiveHangover ||
          _length >= config.maxUtteranceSeconds) {
        endedSpeech = true;
        keepUtterance = _voiced >= config.minSpeechSeconds;
        resetUtterance();
      }
    }

    if (rms > _peak) _peak = rms;
    double? meterLevel;
    if (_elapsedSeconds - _meterAt >= config.meterIntervalSeconds) {
      _meterAt = _elapsedSeconds;
      meterLevel = rmsToMeterLevel(_peak);
      _peak = 0;
    }

    return VadResult(
      startedSpeech: startedSpeech,
      prerollPcm: prerollPcm,
      endedSpeech: endedSpeech,
      keepUtterance: keepUtterance,
      meterLevel: meterLevel,
      isAutoRecording: _autoRecording,
    );
  }

  void _pushPreroll(Uint8List bytes) {
    if (_prerollCapacityBytes == 0) return;
    if (bytes.length >= _prerollCapacityBytes) {
      final tail = bytes.sublist(bytes.length - _prerollCapacityBytes);
      _prerollRing.setRange(0, _prerollCapacityBytes, tail);
      _prerollWritePos = 0;
      _prerollFilled = _prerollCapacityBytes;
      return;
    }

    final firstPart = math.min(
      bytes.length,
      _prerollCapacityBytes - _prerollWritePos,
    );
    _prerollRing.setRange(
      _prerollWritePos,
      _prerollWritePos + firstPart,
      bytes,
      0,
    );
    final remainder = bytes.length - firstPart;
    if (remainder > 0) {
      _prerollRing.setRange(0, remainder, bytes, firstPart);
    }
    _prerollWritePos =
        (_prerollWritePos + bytes.length) % _prerollCapacityBytes;
    _prerollFilled = math.min(
      _prerollCapacityBytes,
      _prerollFilled + bytes.length,
    );
  }

  Uint8List _drainPreroll() {
    if (_prerollFilled == 0) return Uint8List(0);
    final out = Uint8List(_prerollFilled);
    if (_prerollFilled < _prerollCapacityBytes) {
      out.setRange(0, _prerollFilled, _prerollRing, 0);
    } else {
      final firstLen = _prerollCapacityBytes - _prerollWritePos;
      out.setRange(0, firstLen, _prerollRing, _prerollWritePos);
      if (_prerollWritePos > 0) {
        out.setRange(firstLen, _prerollFilled, _prerollRing, 0);
      }
    }
    _prerollWritePos = 0;
    _prerollFilled = 0;
    return out;
  }

  /// Compute normalized RMS in [0.0, 1.0] for 16-bit little-endian PCM bytes.
  static double computeRmsPcm16(Uint8List pcmBytes) {
    final sampleCount = pcmBytes.length ~/ 2;
    if (sampleCount == 0) return 0;
    final view = ByteData.sublistView(pcmBytes);
    var sum = 0.0;
    for (var i = 0; i < sampleCount; i++) {
      final sample = view.getInt16(i * 2, Endian.little) / 32768.0;
      sum += sample * sample;
    }
    return math.sqrt(sum / sampleCount);
  }

  /// Map RMS amplitude to [0.0, 1.0] spanning -60 dBFS to -10 dBFS (matching `chat.html`).
  static double rmsToMeterLevel(double rms) {
    final db = 20.0 * math.log(rms + 1e-9) / math.ln10;
    return ((db + 60.0) / 50.0).clamp(0.0, 1.0);
  }
}
