import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/vad_detector.dart';

Uint8List _constantPcm16(int sampleCount, int amplitude) {
  final out = Uint8List(sampleCount * 2);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < sampleCount; i++) {
    view.setInt16(i * 2, amplitude, Endian.little);
  }
  return out;
}

void main() {
  group('VadDetector', () {
    test('detects speech onset, preserves preroll, and ends after hangover', () {
      final vad = VadDetector(config: const VadConfig(sampleRate: 16000));
      // 50 ms frame = 800 samples.
      final quiet = _constantPcm16(800, 100);
      final loud = _constantPcm16(800, 8000);

      // Feed 0.4 s of quiet to fill 0.3 s preroll ring.
      for (var i = 0; i < 8; i++) {
        final r = vad.processPcm16(
          quiet,
          manualRecording: false,
          isBotPlaying: false,
        );
        expect(r.startedSpeech, isFalse);
      }

      // 0.15 s onset => 3 frames of 50 ms loud audio triggers speech start.
      VadResult? started;
      for (var i = 0; i < 4; i++) {
        final r = vad.processPcm16(
          loud,
          manualRecording: false,
          isBotPlaying: false,
        );
        if (r.startedSpeech) {
          started = r;
          break;
        }
      }
      expect(started, isNotNull);
      expect(started!.prerollPcm, isNotNull);
      // 0.3 s at 16 kHz 16-bit mono = 9600 bytes.
      expect(started.prerollPcm!.length, 9600);
      expect(vad.isAutoRecording, isTrue);

      // Continue speaking for 0.3 s so voiced >= minSpeechSeconds (0.3 s).
      for (var i = 0; i < 6; i++) {
        vad.processPcm16(loud, manualRecording: false, isBotPlaying: false);
      }

      // With a 1.5 s hangover override, a 1.0 s pause does NOT cut off speech.
      for (var i = 0; i < 20; i++) {
        final r = vad.processPcm16(
          quiet,
          manualRecording: false,
          isBotPlaying: false,
          hangoverSeconds: 1.5,
        );
        expect(r.endedSpeech, isFalse);
      }

      // Resume briefly, then pause for 0.85 s (17 frames of 50 ms) under the 0.8 s default.
      for (var i = 0; i < 3; i++) {
        vad.processPcm16(loud, manualRecording: false, isBotPlaying: false);
      }
      VadResult? ended;
      for (var i = 0; i < 18; i++) {
        final r = vad.processPcm16(
          quiet,
          manualRecording: false,
          isBotPlaying: false,
        );
        if (r.endedSpeech) {
          ended = r;
          break;
        }
      }
      expect(ended, isNotNull);
      expect(ended!.keepUtterance, isTrue);
      expect(vad.isAutoRecording, isFalse);
    });

    test('requires longer onset while bot is playing to resist echo', () {
      final vad = VadDetector(config: const VadConfig(sampleRate: 16000));
      final loud = _constantPcm16(800, 8000); // 50 ms

      // 4 frames (0.20 s) is enough when idle (0.15 s) but NOT while playing (0.35 s).
      for (var i = 0; i < 4; i++) {
        final r = vad.processPcm16(
          loud,
          manualRecording: false,
          isBotPlaying: true,
        );
        expect(r.startedSpeech, isFalse);
      }

      // 3 more frames reaches 0.35 s onsetPlaying and triggers barge-in.
      var triggered = false;
      for (var i = 0; i < 4; i++) {
        final r = vad.processPcm16(
          loud,
          manualRecording: false,
          isBotPlaying: true,
        );
        if (r.startedSpeech) {
          triggered = true;
          break;
        }
      }
      expect(triggered, isTrue);
    });

    test('discards utterances shorter than minSpeechSeconds', () {
      final vad = VadDetector(config: const VadConfig(sampleRate: 16000));
      final quiet = _constantPcm16(800, 50);
      final loud = _constantPcm16(800, 8000);

      // Just barely trigger onset (0.15 s voiced < 0.3 s minSpeech).
      for (var i = 0; i < 3; i++) {
        vad.processPcm16(loud, manualRecording: false, isBotPlaying: false);
      }
      expect(vad.isAutoRecording, isTrue);

      VadResult? ended;
      for (var i = 0; i < 18; i++) {
        final r = vad.processPcm16(
          quiet,
          manualRecording: false,
          isBotPlaying: false,
        );
        if (r.endedSpeech) {
          ended = r;
          break;
        }
      }
      expect(ended, isNotNull);
      expect(ended!.keepUtterance, isFalse);
    });
  });
}
