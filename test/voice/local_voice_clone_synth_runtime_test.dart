import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_model.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_sample.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_synth.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_audio.dart';
import 'package:hermes_android/core/services/voice/model_download.dart';

void main() {
  final syntheticPath = Platform.environment['POCKET_TTS_SYNTHETIC_WAV'];
  test(
    'official PocketTTS install and native synthesis with synthetic speech',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'pocket-runtime-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final model = LocalVoiceCloneModel(directory);
      final stopwatch = Stopwatch()..start();
      await expectLater(
        model.install(
          onProgress: (progress) {
            if (progress > 0) model.cancelInstall();
          },
        ),
        throwsA(isA<ModelDownloadCancelled>()),
      );
      expect(await model.installed, isFalse);
      expect(await directory.list().toList(), isEmpty);
      final progress = <double>[];
      await model.install(onProgress: progress.add);
      expect(progress.first, 0);
      expect(progress.last, 1);
      expect(progress.take(progress.length - 1), everyElement(lessThan(1)));
      expect(await model.installed, isTrue);
      final models = await model.requireInstalled();
      expect(await Directory('${models.path}/test_wavs').exists(), isFalse);
      expect(await File('${models.path}/LICENSE').exists(), isTrue);
      stdout.writeln(
        'Pinned model installed in ${stopwatch.elapsedMilliseconds} ms',
      );

      final reference = await LocalVoiceCloneSample.importFile(
        File(syntheticPath!),
      );
      stopwatch.reset();
      final synth = LocalVoiceCloneSynth();
      final wav = await synth.synthesize(
        modelDirectory: models,
        referenceWav: reference,
        text: 'This voice was generated entirely on this device.',
      );
      final pcm = ByteData.sublistView(wav);
      expect(String.fromCharCodes(wav.take(4)), 'RIFF');
      expect(String.fromCharCodes(wav.skip(8).take(4)), 'WAVE');
      expect(pcm.getUint16(20, Endian.little), 1);
      expect(pcm.getUint16(22, Endian.little), 1);
      expect(pcm.getUint32(24, Endian.little), 24000);
      expect(pcm.getUint16(34, Endian.little), 16);
      expect(pcm.getUint32(40, Endian.little), wav.length - 44);
      expect(pcm.getUint32(4, Endian.little), wav.length - 8);
      expect(wav.length, greaterThan(48044));
      expect(wav.skip(44).any((byte) => byte != 0), isTrue);
      expect(wav, isNot(orderedEquals(reference)));
      stdout.writeln(
        'Native synthesis took ${stopwatch.elapsedMilliseconds} ms; '
        'WAV ${wav.length} bytes, ${(wav.length - 44) ~/ 2} samples at 24000 Hz',
      );
      final outputPath = Platform.environment['POCKET_TTS_OUTPUT_WAV'];
      if (outputPath != null) await File(outputPath).writeAsBytes(wav);

      final comparison = await LocalVoiceProfileAudio.compare(
        reference: reference,
        clone: wav,
        referenceTranscript: '',
        text: 'This voice was generated entirely on this device.',
        tuning: const VoiceProfileTuning(outputDb: -6),
      );
      expect(comparison.original.wav, orderedEquals(reference));
      expect(comparison.clone.wav, orderedEquals(wav));
      expect(comparison.tuned.wav, isNot(orderedEquals(wav)));
      expect(
        comparison.tuned.metrics.durationSeconds,
        comparison.clone.metrics.durationSeconds,
      );
      expect(
        comparison.tuned.metrics.levelDbfs - comparison.clone.metrics.levelDbfs,
        closeTo(-6, 0.1),
      );
      expect(comparison.sameWords, isFalse);
      expect(comparison.original.metrics.scriptWordsPerMinute, isNull);
      stdout.writeln(
        'Real generated speech passed the profile comparison and level tuning checks',
      );

      final scores = File('${models.path}/token_scores.json');
      final original = await scores.readAsBytes();
      final damaged = Uint8List.fromList(original)..[0] ^= 1;
      await scores.writeAsBytes(damaged);
      expect(await model.installed, isFalse);
      await expectLater(
        synth.synthesize(
          modelDirectory: models,
          referenceWav: reference,
          text: 'Test.',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('damaged'),
          ),
        ),
      );
      await scores.writeAsBytes(original);
      expect(
        await LocalVoiceCloneModel.verifyInstalledDirectory(models),
        isTrue,
      );
    },
    skip: syntheticPath == null
        ? 'Set POCKET_TTS_SYNTHETIC_WAV to a synthetic speech WAV.'
        : false,
    timeout: const Timeout(Duration(minutes: 7)),
  );
}
