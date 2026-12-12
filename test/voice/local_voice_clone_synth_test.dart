import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_synth.dart';

void main() {
  test(
    'rejects a malformed reference before loading native bindings',
    () async {
      await expectLater(
        LocalVoiceCloneSynth().synthesize(
          modelDirectory: Directory.systemTemp,
          referenceWav: Uint8List.fromList([1, 2, 3, 4]),
          text: 'This is a test.',
        ),
        throwsFormatException,
      );
    },
  );

  test('a second owner cannot initiate or cancel the active job', () async {
    final first = LocalVoiceCloneSynth();
    final second = LocalVoiceCloneSynth();
    final wavWithInvalidHeader = Uint8List(44);
    final active = first.synthesize(
      modelDirectory: Directory.systemTemp,
      referenceWav: wavWithInvalidHeader,
      text: 'First job.',
    );
    final failed = expectLater(active, throwsFormatException);
    final competing = second.synthesize(
      modelDirectory: Directory.systemTemp,
      referenceWav: wavWithInvalidHeader,
      text: 'Second job.',
    );
    final rejected = expectLater(competing, throwsStateError);
    await second.cancel();
    await rejected;
    await failed;
  });

  test(
    'the owner can cancel delivery without freeing the worker slot',
    () async {
      final owner = LocalVoiceCloneSynth();
      final wavWithInvalidHeader = Uint8List(44);
      Future<Uint8List> synthesize() => owner.synthesize(
        modelDirectory: Directory.systemTemp,
        referenceWav: wavWithInvalidHeader,
        text: 'Cancelled job.',
      );
      final active = expectLater(
        synthesize(),
        throwsA(isA<LocalVoiceCloneSynthesisCancelled>()),
      );
      final cancelled = owner.cancel();
      await expectLater(synthesize(), throwsStateError);
      await active;
      await cancelled;

      // The rejected caller does not kill the worker with potential FFI state.
      // Verify the worker's error eventually frees the slot for a new job.
      final stopwatch = Stopwatch()..start();
      while (true) {
        try {
          await synthesize();
          fail('An invalid WAV must always fail.');
        } on FormatException {
          break;
        } on StateError {
          if (stopwatch.elapsed > const Duration(seconds: 3)) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
    },
  );
}
