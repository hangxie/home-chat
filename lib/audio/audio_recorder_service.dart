import 'dart:async';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;
import 'package:record/record.dart';

import '../core/constants.dart';

/// Abstraction for streaming 16-bit LE mono PCM audio from the microphone.
abstract class AudioCapture {
  bool get usesCommunicationRoute;
  Future<bool> hasPermission();
  Future<Stream<Uint8List>> startPcmStream({
    bool handsFree = false,
    int sampleRate = AppConstants.sttSampleRate,
    bool voiceCommunication = false,
  });
  Future<void> stop({bool keepBluetooth = false});
  bool get holdingBluetooth;
  Future<void> releaseBluetooth();
  Future<void> dispose();
}

typedef AndroidCaptureRoute = ({
  AndroidRecordConfig config,
  InputDevice? mic,
  bool bluetooth,
  AudioInterruptionMode interruption,
});

/// Keep the recorder plugin in charge of connecting and releasing Bluetooth.
/// Its speakerphone override would replace the headset it just selected.
AndroidCaptureRoute androidCaptureRoute({
  required bool bargeIn,
  required Iterable<InputDevice> inputs,
  required Iterable<AndroidAudioDeviceType> outputs,
}) {
  // Match the plugin's preference when the same headset offers LE and SCO.
  InputDevice? find(InputDeviceType type) =>
      inputs.where((device) => device.type == type).firstOrNull;
  final mic =
      find(InputDeviceType.bluetoothLe) ?? find(InputDeviceType.bluetoothSco);
  final bluetooth =
      mic != null || outputs.contains(AndroidAudioDeviceType.bluetoothSco);
  final wired =
      find(InputDeviceType.wiredHeadset) != null ||
      find(InputDeviceType.usb) != null ||
      outputs.contains(AndroidAudioDeviceType.wiredHeadset) ||
      outputs.contains(AndroidAudioDeviceType.usbHeadset);
  final mediaOnly = outputs.any(
    const {
      AndroidAudioDeviceType.bluetoothA2dp,
      AndroidAudioDeviceType.bus,
      AndroidAudioDeviceType.remoteSubmix,
      AndroidAudioDeviceType.usbAccessory,
      AndroidAudioDeviceType.wiredHeadphones,
      AndroidAudioDeviceType.hearingAid,
    }.contains,
  );
  final communication = bluetooth || (bargeIn && (wired || !mediaOnly));
  return (
    mic: mic,
    bluetooth: bluetooth,
    // AudioSession already owns focus. The recorder would request MEDIA focus
    // again, then pause indefinitely when Android Auto takes transient focus.
    interruption: bluetooth
        ? AudioInterruptionMode.none
        : AudioInterruptionMode.pause,
    config: AndroidRecordConfig(
      audioSource: communication || bargeIn
          ? AndroidAudioSource.voiceCommunication
          : AndroidAudioSource.mic,
      audioManagerMode: communication
          ? AudioManagerMode.modeInCommunication
          : AudioManagerMode.modeNormal,
      speakerphone: communication && !bluetooth && !wired,
    ),
  );
}

/// Native Android/iOS microphone capture backed by the `record` plugin.
class RecordAudioCapture implements AudioCapture {
  RecordAudioCapture([AudioRecorder? recorder])
    : _recorder = recorder ?? AudioRecorder();

  final AudioRecorder _recorder;

  @override
  bool usesCommunicationRoute = false;
  bool _ownsMode = false;
  @override
  bool holdingBluetooth = false;

  Future<AndroidCaptureRoute> _androidRoute(bool bargeIn) async {
    try {
      final inputs = await _recorder.listInputDevices();
      final outputs = await AndroidAudioManager().getDevices(
        AndroidGetAudioDevicesFlags.outputs,
      );
      return androidCaptureRoute(
        bargeIn: bargeIn,
        inputs: inputs,
        outputs: outputs.map((device) => device.type),
      );
    } catch (_) {
      // Let Android choose the device if enumeration fails.
      return (
        mic: null,
        bluetooth: false,
        interruption: AudioInterruptionMode.pause,
        config: const AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceCommunication,
        ),
      );
    }
  }

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<Stream<Uint8List>> startPcmStream({
    bool handsFree = false,
    int sampleRate = AppConstants.sttSampleRate,
    bool voiceCommunication = false,
  }) async {
    final android = defaultTargetPlatform == TargetPlatform.android;
    await releaseBluetooth();
    final route = android ? await _androidRoute(voiceCommunication) : null;
    // Own Bluetooth mode across capture and playback, including when the
    // user switches hands-free off before the last audio packet has played.
    final holdMode = route?.bluetooth == true;
    final config = RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: sampleRate,
      numChannels: 1,
      echoCancel: voiceCommunication,
      noiseSuppress: voiceCommunication,
      autoGain: true,
      device: route?.mic,
      // The hands-free service handles focus changes on every Android route.
      audioInterruption: android && handsFree
          ? AudioInterruptionMode.none
          : route?.interruption ?? AudioInterruptionMode.pause,
      androidConfig: holdMode
          ? const AndroidRecordConfig(
              audioSource: AndroidAudioSource.voiceCommunication,
            )
          : route?.config ?? const AndroidRecordConfig(),
      iosConfig: const IosRecordConfig(
        categoryOptions: [
          IosAudioCategoryOption.defaultToSpeaker,
          IosAudioCategoryOption.allowBluetooth,
          IosAudioCategoryOption.allowBluetoothA2DP,
        ],
      ),
    );
    if (holdMode) {
      await AndroidAudioManager().setMode(
        AndroidAudioHardwareMode.inCommunication,
      );
      _ownsMode = true;
    }
    final Stream<Uint8List> stream;
    try {
      stream = await _recorder.startStream(config);
    } catch (_) {
      await _resetMode();
      rethrow;
    }
    usesCommunicationRoute = route != null
        ? route.config.audioManagerMode == AudioManagerMode.modeInCommunication
        : voiceCommunication;
    return stream;
  }

  @override
  Future<void> stop({bool keepBluetooth = false}) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      if (await _recorder.isRecording()) await _recorder.stop();
      return;
    }
    try {
      if (keepBluetooth && _ownsMode) {
        // record_android.stop closes AudioRecord but retains the SCO client.
        await _recorder.stop();
        holdingBluetooth = true;
      } else {
        // Streaming PCM is already in Dart. cancel also releases SCO.
        await _recorder.cancel();
      }
    } finally {
      if (!holdingBluetooth) await _resetMode();
    }
  }

  @override
  Future<void> releaseBluetooth() async {
    if (!holdingBluetooth) return;
    holdingBluetooth = false;
    try {
      await _recorder.cancel();
    } finally {
      await _resetMode();
    }
  }

  Future<void> _resetMode() async {
    if (!_ownsMode) return;
    _ownsMode = false;
    await AndroidAudioManager().setMode(AndroidAudioHardwareMode.normal);
  }

  @override
  Future<void> dispose() async {
    await _resetMode();
    await _recorder.dispose();
  }
}
