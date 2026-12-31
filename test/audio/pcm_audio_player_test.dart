import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/pcm_audio_player.dart';

class _FakePcmBackend implements PcmSoundBackend {
  int setupCalls = 0;
  int releaseCalls = 0;
  bool? lastVoiceCommunication;
  final List<Uint8List> fed = [];
  VoidCallback? onDrained;

  @override
  Future<void> feed(Uint8List pcmBytes) async {
    fed.add(Uint8List.fromList(pcmBytes));
  }

  @override
  Future<void> release() async {
    releaseCalls++;
  }

  @override
  void setOnDrainedCallback(VoidCallback? callback) {
    onDrained = callback;
  }

  @override
  Future<void> setup({
    required int sampleRate,
    required int channelCount,
    required bool voiceCommunication,
  }) async {
    setupCalls++;
    lastVoiceCommunication = voiceCommunication;
  }
}

void main() {
  test(
    'finishStream completes cleanly when onDrained fires before finishStream',
    () async {
      final backend = _FakePcmBackend();
      final player = FlutterPcmAudioPlayer(
        backend: backend,
        hardwareTailBuffer: Duration.zero,
      );

      await player.enqueue(
        Uint8List.fromList([1, 0, 2, 0, 3, 0, 4, 0]),
        voiceCommunication: true,
      );
      expect(player.isPlaying, isTrue);
      expect(backend.lastVoiceCommunication, isTrue);

      // Native queue drains BEFORE finishStream() is called.
      backend.onDrained?.call();

      await player.finishStream().timeout(const Duration(seconds: 1));
      expect(player.isPlaying, isFalse);
      expect(backend.releaseCalls, 1);
    },
  );

  test(
    'finishStream waits for onDrained when native buffer is still playing',
    () async {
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

      backend.onDrained?.call();
      await future.timeout(const Duration(seconds: 1));
      expect(done, isTrue);
      expect(player.isPlaying, isFalse);
      expect(backend.releaseCalls, 1);
    },
  );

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
