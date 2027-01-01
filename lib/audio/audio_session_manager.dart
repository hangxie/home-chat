import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';

/// Configures the OS audio session for voice chat (full-duplex hardware AEC when
/// [voiceCommunication] is true, or clean media/speech routing otherwise).
abstract class AudioSessionConfigurator {
  Future<void> ensureConfigured({
    bool voiceCommunication = false,
    bool renewFocus = false,
  });
}

class NativeAudioSessionConfigurator implements AudioSessionConfigurator {
  bool? _configuredVoiceComm;

  @override
  Future<void> ensureConfigured({
    bool voiceCommunication = false,
    bool renewFocus = false,
  }) async {
    final session = await AudioSession.instance;
    final android = defaultTargetPlatform == TargetPlatform.android;
    // audio_session reuses its native AudioFocusRequest until explicitly
    // abandoned, including its original usage and transient focus loss.
    if (android &&
        (renewFocus ||
            (_configuredVoiceComm != null &&
                _configuredVoiceComm != voiceCommunication))) {
      await session.setActive(false);
    }
    if (_configuredVoiceComm == voiceCommunication) {
      // Calls and stopping the foreground service release Android focus.
      if (android) {
        await _activate(session, renewFocus);
      }
      return;
    }
    await session.configure(
      AudioSessionConfiguration(
        avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
        avAudioSessionCategoryOptions:
            AVAudioSessionCategoryOptions.defaultToSpeaker |
            AVAudioSessionCategoryOptions.allowBluetooth |
            AVAudioSessionCategoryOptions.allowBluetoothA2dp,
        avAudioSessionMode: AVAudioSessionMode.voiceChat,
        avAudioSessionRouteSharingPolicy:
            AVAudioSessionRouteSharingPolicy.defaultPolicy,
        avAudioSessionSetActiveOptions: AVAudioSessionSetActiveOptions.none,
        androidAudioAttributes: AndroidAudioAttributes(
          contentType: AndroidAudioContentType.speech,
          flags: AndroidAudioFlags.none,
          usage: voiceCommunication
              ? AndroidAudioUsage.voiceCommunication
              : AndroidAudioUsage.media,
        ),
        androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
        androidWillPauseWhenDucked: true,
      ),
    );
    await _activate(session, renewFocus);
    _configuredVoiceComm = voiceCommunication;
  }

  Future<void> _activate(AudioSession session, bool renewFocus) async {
    if (!await session.setActive(true) &&
        defaultTargetPlatform == TargetPlatform.android) {
      // Discard the failed request so the next turn can try again.
      await session.setActive(false);
      if (renewFocus) throw StateError('Android denied media playback focus');
    }
  }
}
