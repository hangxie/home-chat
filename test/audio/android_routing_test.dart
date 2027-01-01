import 'package:audio_session/audio_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/audio/audio_recorder_service.dart';
import 'package:record/record.dart';

void main() {
  const phone = InputDevice(
    id: '1',
    label: 'Phone',
    type: InputDeviceType.builtIn,
  );
  for (final bargeIn in [true, false]) {
    for (final headset in [
      InputDeviceType.bluetoothSco,
      InputDeviceType.bluetoothLe,
    ]) {
      test('$headset uses duplex audio with barge-in $bargeIn', () {
        final (:config, :mic, :interruption, :bluetooth) = androidCaptureRoute(
          bargeIn: bargeIn,
          inputs: [
            phone,
            InputDevice(id: '2', label: 'Car', type: headset),
          ],
          outputs: [AndroidAudioDeviceType.bluetoothA2dp],
        );
        expect(config.audioManagerMode, AudioManagerMode.modeInCommunication);
        expect(config.audioSource, AndroidAudioSource.voiceCommunication);
        expect(interruption, AudioInterruptionMode.none);
        expect(bluetooth, isTrue);
        expect(mic?.id, '2');
        expect(config.manageBluetooth, isTrue);
        expect(config.speakerphone, isFalse);
      });
    }

    test('phone alone preserves speaker behavior with barge-in $bargeIn', () {
      final (:config, :mic, :interruption, :bluetooth) = androidCaptureRoute(
        bargeIn: bargeIn,
        inputs: [phone],
        outputs: [AndroidAudioDeviceType.builtInSpeaker],
      );
      expect(interruption, AudioInterruptionMode.pause);
      expect(bluetooth, isFalse);
      expect(mic, isNull);
      expect(config.speakerphone, bargeIn);
      expect(
        config.audioManagerMode,
        bargeIn
            ? AudioManagerMode.modeInCommunication
            : AudioManagerMode.modeNormal,
      );
    });
  }

  test('car SCO uses session focus even before the mic appears', () {
    final route = androidCaptureRoute(
      bargeIn: true,
      inputs: [phone],
      outputs: [AndroidAudioDeviceType.bluetoothSco],
    );
    expect(route.interruption, AudioInterruptionMode.none);
    expect(route.config.speakerphone, isFalse);
  });

  for (final output in [
    AndroidAudioDeviceType.bluetoothA2dp,
    AndroidAudioDeviceType.bus,
    AndroidAudioDeviceType.remoteSubmix,
  ]) {
    test('$output keeps media playback when no headset mic is exposed', () {
      final (:config, :mic, :interruption, :bluetooth) = androidCaptureRoute(
        bargeIn: true,
        inputs: [phone],
        outputs: [output],
      );
      expect(config.speakerphone, isFalse);
      expect(interruption, AudioInterruptionMode.pause);
      expect(bluetooth, isFalse);
      expect(mic, isNull);
      expect(config.audioManagerMode, AudioManagerMode.modeNormal);
    });
  }
}
