import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/wav_encoder.dart';

void main() {
  test('encodeWavPcm16 writes valid RIFF/WAVE header and payload', () {
    final chunk1 = Uint8List.fromList([1, 2, 3, 4]);
    final chunk2 = Uint8List.fromList([
      5,
      6,
      7,
      8,
      9,
    ]); // odd trailing byte trimmed
    final wav = encodeWavPcm16([chunk1, chunk2], sampleRate: 16000);

    expect(wav.length, 44 + 8);
    expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
    expect(ascii.decode(wav.sublist(8, 16)), 'WAVEfmt ');
    expect(ascii.decode(wav.sublist(36, 40)), 'data');

    final header = ByteData.sublistView(wav, 0, 44);
    expect(header.getUint32(4, Endian.little), 36 + 8);
    expect(header.getUint16(20, Endian.little), 1); // PCM
    expect(header.getUint16(22, Endian.little), 1); // mono
    expect(header.getUint32(24, Endian.little), 16000);
    expect(header.getUint32(28, Endian.little), 32000);
    expect(header.getUint16(32, Endian.little), 2);
    expect(header.getUint16(34, Endian.little), 16);
    expect(header.getUint32(40, Endian.little), 8);
    expect(wav.sublist(44), [1, 2, 3, 4, 5, 6, 7, 8]);
  });
}
