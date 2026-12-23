import 'dart:typed_data';

Uint8List voiceWav({
  int rate = 24000,
  int channels = 1,
  List<int> pcm = const [1, 2, 3, 4],
  bool withMetadata = false,
}) {
  final extra = withMetadata ? 12 : 0;
  final wav = Uint8List(44 + extra + pcm.length);
  final data = ByteData.sublistView(wav);
  wav.setAll(0, 'RIFF'.codeUnits);
  data.setUint32(4, wav.length - 8, Endian.little);
  wav.setAll(8, 'WAVEfmt '.codeUnits);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * channels * 2, Endian.little);
  data.setUint16(32, channels * 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  if (withMetadata) {
    wav.setAll(36, 'JUNK'.codeUnits);
    data.setUint32(40, 3, Endian.little);
    wav.setAll(44, 'tag'.codeUnits);
  }
  wav.setAll(36 + extra, 'data'.codeUnits);
  data.setUint32(40 + extra, pcm.length, Endian.little);
  wav.setAll(44 + extra, pcm);
  return wav;
}
