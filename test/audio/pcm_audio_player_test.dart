import 'dart:typed_data';

import 'package:flutter_pcm_sound/flutter_pcm_sound.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/pcm_audio_player.dart';

class _FakePcmBackend implements PcmSoundBackend {
  int setupCalls = 0;
  int releaseCalls = 0;
  final List<Uint8List> fed = [];
  void Function(int remainingFrames)? callback;

  @override
  Future<void> feed(PcmArrayInt16 buffer) async {
    fed.add(Uint8List.fromList(buffer.bytes.buffer.asUint8List()));
  }

  @override
  Future<void> release() async {
    releaseCalls++;
  }

  @override
  void setFeedCallback(void Function(int remainingFrames)? callback) {
    this.callback = callback;
  }

  @override
  Future<void> setFeedThreshold(int threshold) async {}

  @override
  Future<void> setLogLevel(LogLevel level) async {}

  @override
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required IosAudioCategory iosAudioCategory,
  }) async {
    setupCalls++;
  }
}

void main() {
  test('finishStream completes cleanly when OnFeedSamples(0) fires before finishStream', () async {
    final backend = _FakePcmBackend();
    final player = FlutterPcmAudioPlayer(
      backend: backend,
      hardwareTailBuffer: Duration.zero,
    );

    await player.enqueue(Uint8List.fromList([1, 0, 2, 0, 3, 0, 4, 0]));
    expect(player.isPlaying, isTrue);

    // Native queue drains BEFORE finishStream() is called.
    backend.callback?.call(0);

    await player.finishStream().timeout(const Duration(seconds: 1));
    expect(player.isPlaying, isFalse);
    expect(backend.releaseCalls, 1);
  });

  test('finishStream waits for OnFeedSamples(0) when native buffer is still draining', () async {
    final backend = _FakePcmBackend();
    final player = FlutterPcmAudioPlayer(
      backend: backend,
      hardwareTailBuffer: Duration.zero,
    );

    await player.enqueue(Uint8List.fromList([1, 0, 2, 0]));
    var done = false;
    final future = player.finishStream().then((_) => done = true);

    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(done, isFalse);

    backend.callback?.call(0);
    await future.timeout(const Duration(seconds: 1));
    expect(done, isTrue);
    expect(player.isPlaying, isFalse);
    expect(backend.releaseCalls, 1);
  });

  test('stop() aborts an active stream immediately', () async {
    final backend = _FakePcmBackend();
    final player = FlutterPcmAudioPlayer(
      backend: backend,
      hardwareTailBuffer: Duration.zero,
    );

    await player.enqueue(Uint8List.fromList([1, 0, 2, 0]));
    final finishFuture = player.finishStream();

    await player.stop();
    await finishFuture.timeout(const Duration(seconds: 1));
    expect(player.isPlaying, isFalse);
    expect(backend.releaseCalls, 1);
  });
}
