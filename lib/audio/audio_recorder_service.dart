import 'dart:async';
import 'dart:typed_data';

import 'package:record/record.dart';

import '../core/constants.dart';

/// Abstraction for streaming 16-bit LE mono PCM audio from the microphone.
abstract class AudioCapture {
  Future<bool> hasPermission();
  Future<Stream<Uint8List>> startPcmStream({
    int sampleRate = AppConstants.sttSampleRate,
    bool voiceCommunication = false,
  });
  Future<void> stop();
  Future<void> dispose();
}

/// Native Android/iOS microphone capture backed by the `record` plugin.
class RecordAudioCapture implements AudioCapture {
  RecordAudioCapture([AudioRecorder? recorder])
    : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<Stream<Uint8List>> startPcmStream({
    int sampleRate = AppConstants.sttSampleRate,
    bool voiceCommunication = false,
  }) async {
    final config = RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: sampleRate,
      numChannels: 1,
      echoCancel: voiceCommunication,
      noiseSuppress: voiceCommunication,
      autoGain: true,
      androidConfig: voiceCommunication
          ? const AndroidRecordConfig(
              audioSource: AndroidAudioSource.voiceCommunication,
              audioManagerMode: AudioManagerMode.modeInCommunication,
              speakerphone: true,
            )
          : const AndroidRecordConfig(
              audioSource: AndroidAudioSource.mic,
              audioManagerMode: AudioManagerMode.modeNormal,
              speakerphone: false,
            ),
      iosConfig: const IosRecordConfig(
        categoryOptions: [
          IosAudioCategoryOption.defaultToSpeaker,
          IosAudioCategoryOption.allowBluetooth,
          IosAudioCategoryOption.allowBluetoothA2DP,
        ],
      ),
    );
    return _recorder.startStream(config);
  }

  @override
  Future<void> stop() async {
    if (await _recorder.isRecording()) {
      await _recorder.stop();
    }
  }

  @override
  Future<void> dispose() => _recorder.dispose();
}
