import 'dart:typed_data';

/// Encodes raw 16-bit little-endian mono PCM chunks into a standard RIFF/WAVE file.
Uint8List encodeWavPcm16(
  List<Uint8List> pcmChunks, {
  int sampleRate = 16000,
  int channels = 1,
}) {
  var dataLength = 0;
  for (final chunk in pcmChunks) {
    dataLength += chunk.length;
  }
  // Ensure even byte length for 16-bit samples.
  dataLength &= ~1;

  final out = Uint8List(44 + dataLength);
  final header = ByteData.sublistView(out, 0, 44);

  void writeAscii(int offset, String value) {
    for (var i = 0; i < value.length; i++) {
      header.setUint8(offset + i, value.codeUnitAt(i));
    }
  }

  final blockAlign = channels * 2;
  final byteRate = sampleRate * blockAlign;

  writeAscii(0, 'RIFF');
  header.setUint32(4, 36 + dataLength, Endian.little);
  writeAscii(8, 'WAVEfmt ');
  header.setUint32(16, 16, Endian.little); // PCM fmt chunk size
  header.setUint16(20, 1, Endian.little); // AudioFormat = 1 (PCM)
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, byteRate, Endian.little);
  header.setUint16(32, blockAlign, Endian.little);
  header.setUint16(34, 16, Endian.little); // BitsPerSample
  writeAscii(36, 'data');
  header.setUint32(40, dataLength, Endian.little);

  var offset = 44;
  var remaining = dataLength;
  for (final chunk in pcmChunks) {
    if (remaining <= 0) break;
    final copyLen = chunk.length <= remaining ? chunk.length : remaining;
    out.setRange(offset, offset + copyLen, chunk, 0);
    offset += copyLen;
    remaining -= copyLen;
  }

  return out;
}
