import 'package:audio_session/audio_session.dart';

/// Configures the OS audio session for voice chat (full-duplex hardware AEC when
/// [voiceCommunication] is true, or clean media/speech routing otherwise).
abstract class AudioSessionConfigurator {
  Future<void> ensureConfigured({bool voiceCommunication = false});
}

class NativeAudioSessionConfigurator implements AudioSessionConfigurator {
  bool? _configuredVoiceComm;

  @override
  Future<void> ensureConfigured({bool voiceCommunication = false}) async {
    if (_configuredVoiceComm == voiceCommunication) return;
    final session = await AudioSession.instance;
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
        androidWillPauseWhenDucked: false,
      ),
    );
    await session.setActive(true);
    _configuredVoiceComm = voiceCommunication;
  }
}
