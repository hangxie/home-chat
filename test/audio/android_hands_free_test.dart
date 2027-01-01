import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/android_hands_free.dart';

class _Session extends Fake implements AudioSession {
  final events = StreamController<AudioInterruptionEvent>.broadcast(sync: true);
  final activations = <bool>[];

  @override
  Stream<AudioInterruptionEvent> get interruptionEventStream => events.stream;

  @override
  Future<bool> setActive(
    bool active, {
    AVAudioSessionSetActiveOptions? avAudioSessionSetActiveOptions,
    AndroidAudioFocusGainType? androidAudioFocusGainType,
    AndroidAudioAttributes? androidAudioAttributes,
    bool? androidWillPauseWhenDucked,
    AudioSessionConfiguration fallbackConfiguration =
        const AudioSessionConfiguration.music(),
  }) async {
    activations.add(active);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.xiehang.home_chat/hands_free');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  test(
    'service start and stop only control call monitoring, not focus',
    () async {
      final session = _Session();
      final service = AndroidHandsFree(session);
      final calls = <bool>[];
      final methods = <String>[];
      final interruptions = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        methods.add(call.method);
        return call.method == 'start' ? false : null;
      });
      final sub = service.interruptions.listen(
        (e) => interruptions.add(e.begin),
      );
      session.events.add(
        AudioInterruptionEvent(true, AudioInterruptionType.pause),
      );
      expect(await service.start((active) async => calls.add(active)), isFalse);
      await messenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('call', true)),
        null,
      );
      expect(calls, [true]);
      await service.stop();
      expect(methods, ['start', 'stop']);
      expect(session.activations, isEmpty);
      session.events.add(
        AudioInterruptionEvent(false, AudioInterruptionType.pause),
      );
      expect(interruptions, [true, false]);
      await service.releaseFocus();
      expect(session.activations, [false]);
      await sub.cancel();
      await session.events.close();
    },
  );
}
