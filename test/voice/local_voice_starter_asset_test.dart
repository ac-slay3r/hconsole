import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_sample.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'the bundle includes only the intended built-in starter reference',
    () async {
      const asset = 'assets/voice_starters/field_notes.wav';
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      expect(
        manifest.listAssets().where(
          (path) => path.startsWith('assets/voice_starters/'),
        ),
        [asset],
      );
      final wav = await rootBundle.load(asset);
      LocalVoiceCloneSample.validate(
        wav.buffer.asUint8List(wav.offsetInBytes, wav.lengthInBytes),
      );
      expect(wav.getUint16(22, Endian.little), 1);
      expect(wav.getUint32(24, Endian.little), 44100);
      expect(wav.getUint16(34, Endian.little), 16);
      expect(wav.lengthInBytes, lessThan(800000));
      expect(wav.lengthInBytes, greaterThan(440000));
      expect(
        wav.buffer
            .asUint8List(wav.offsetInBytes + 44, wav.lengthInBytes - 44)
            .any((byte) => byte != 0),
        isTrue,
      );
    },
  );
}
