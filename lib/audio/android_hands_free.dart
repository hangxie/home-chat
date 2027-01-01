import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';

import 'pcm_audio_player.dart';

abstract interface class HandsFreeService {
  Future<bool> start(Future<void> Function(bool) onCall);
  Future<void> stop();
  Future<void> releaseFocus();
}

class AndroidHandsFree implements HandsFreeService {
  AndroidHandsFree(this.player);
  final FlutterPcmAudioPlayer player;
  static const _channel = MethodChannel('com.xiehang.home_chat/hands_free');
  StreamSubscription<AudioInterruptionEvent>? _focus;

  @override
  Future<bool> start(Future<void> Function(bool) onCall) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'call') await onCall(call.arguments as bool);
    });
    final session = await AudioSession.instance;
    _focus = session.interruptionEventStream.listen((event) {
      // Android Auto can also take focus while establishing SCO. Only pause
      // speech already in progress, never the recorder or a future reply.
      if (!event.begin) {
        unawaited(player.setPaused(false));
      } else if (event.type != AudioInterruptionType.unknown &&
          player.isPlaying) {
        unawaited(player.setPaused(true));
      } else if (event.type == AudioInterruptionType.unknown &&
          player.isPlaying) {
        unawaited(player.stop());
      }
    });
    return await _channel.invokeMethod<bool>('start') ?? false;
  }

  @override
  Future<void> releaseFocus() async {
    await (await AudioSession.instance).setActive(false);
  }

  @override
  Future<void> stop() async {
    _channel.setMethodCallHandler(null);
    await _focus?.cancel();
    _focus = null;
    await player.setPaused(false);
    await _channel.invokeMethod<void>('stop');
    if (!player.isPlaying) await releaseFocus();
  }
}
