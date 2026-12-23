import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_model.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_sample.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_synth.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_audio.dart';
import 'package:hermes_android/core/services/voice/local_voice_starter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final modelRoot = Platform.environment['POCKET_TTS_VERIFIED_MODEL_ROOT'];
  test(
    'the bundled synthetic starter generates non-silent new text with Pocket TTS',
    () async {
      // Use the ordinary app verification and local inference paths. Never
      // install or download anything in this fixture.
      final model = LocalVoiceCloneModel(Directory(modelRoot!));
      expect(await model.installed, isTrue);
      final directory = await model.requireInstalled();
      expect(await Directory('${directory.path}/test_wavs').exists(), isFalse);
      const library = LocalVoiceStarterLibrary();
      final starter = await library.load(VoiceStarterVariation.balanced);
      final referenceDigest = sha256.convert(starter.wav);
      const text = 'The small notebook belongs beside the window.';
      expect(text, isNot(starter.transcript));
      final timer = Stopwatch()..start();
      final wav = await LocalVoiceCloneSynth().synthesize(
        modelDirectory: directory,
        referenceWav: starter.wav,
        text: text,
      );
      final synthesisMs = timer.elapsedMilliseconds;
      LocalVoiceCloneSample.validate(wav);
      expect(ByteData.sublistView(wav).getUint32(24, Endian.little), 24000);
      expect(
        LocalVoiceProfileAudio.wavDuration(wav),
        greaterThan(const Duration(seconds: 1)),
      );
      final variationDigests = <Digest>{};
      for (final variation in VoiceStarterVariation.values) {
        final output = await LocalVoiceProfileAudio.tune(wav, variation.tuning);
        final bytes = ByteData.sublistView(output);
        var substantialSamples = 0;
        var peak = 0;
        for (var i = 44; i < output.length; i += 2) {
          final magnitude = bytes.getInt16(i, Endian.little).abs();
          if (magnitude > peak) peak = magnitude;
          if (magnitude >= 256) substantialSamples++;
        }
        expect(substantialSamples, greaterThan(2400));
        final digest = sha256.convert(output);
        variationDigests.add(digest);
        stdout.writeln(
          '${variation.label}: ${output.length} bytes, peak $peak, SHA-256 $digest',
        );
        final outputDirectory =
            Platform.environment['POCKET_TTS_STARTER_OUTPUT_DIR'];
        if (outputDirectory != null) {
          await File(
            '$outputDirectory/${variation.name}.wav',
          ).writeAsBytes(output);
        }
      }
      expect(variationDigests, hasLength(VoiceStarterVariation.values.length));
      expect(sha256.convert(starter.wav), referenceDigest);
      stdout.writeln(
        'Pocket TTS generated the new script in $synthesisMs ms (Linux host).',
      );
    },
    skip: modelRoot == null
        ? 'Set POCKET_TTS_VERIFIED_MODEL_ROOT to the parent of a verified Pocket model directory.'
        : false,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
