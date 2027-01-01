import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';

abstract interface class HandsFreeService {
  Stream<AudioInterruptionEvent> get interruptions;
  Future<bool> start(Future<void> Function(bool) onCall);
  Future<void> stop();
  Future<void> releaseFocus();
}

class AndroidHandsFree implements HandsFreeService {
  AndroidHandsFree(this._session);

  final AudioSession _session;
  static const _channel = MethodChannel('com.xiehang.home_chat/hands_free');

  // Focus belongs to the whole conversation, including foreground-only turns.
  @override
  Stream<AudioInterruptionEvent> get interruptions =>
      _session.interruptionEventStream;

  @override
  Future<bool> start(Future<void> Function(bool) onCall) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'call') await onCall(call.arguments as bool);
    });
    return await _channel.invokeMethod<bool>('start') ?? false;
  }

  @override
  Future<void> releaseFocus() async {
    await _session.setActive(false);
  }

  @override
  Future<void> stop() async {
    _channel.setMethodCallHandler(null);
    await _channel.invokeMethod<void>('stop');
  }
}
