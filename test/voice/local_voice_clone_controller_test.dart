import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  final sample = voiceWav();

  LocalVoiceCloneController setup({
    Future<void> Function(Uint8List, String)? play,
    Future<void> Function(Uint8List)? save,
    Future<void> Function()? delete,
    Future<void> Function(void Function(double))? download,
    Future<bool> Function()? checkModel,
    Future<void> Function()? prepareRecording,
    Future<void> Function()? cancelRecording,
    bool hasSaved = false,
  }) => LocalVoiceCloneController(
    checkModel: checkModel ?? () async => true,
    downloadModel: download ?? (_) async => fail('Unexpected download'),
    checkSavedVoice: () async => hasSaved,
    saveVoice: save ?? (_) async => fail('Unexpected save'),
    deleteVoice: delete ?? () async => fail('Unexpected removal'),
    record: () async => fail('Unexpected microphone use'),
    finishRecording: () async => fail('Unexpected recording'),

    playPreview: play ?? (_, _) async => fail('Unexpected preview'),
    cancelPreview: () async {},
    closeRecorder: () async {},
    prepareRecording: prepareRecording,
    cancelRecording: cancelRecording,
  );

  test('save requires a completed preview of that exact draft', () async {
    final heard = <Uint8List>[];
    final saved = <Uint8List>[];
    final controller = setup(
      play: (audio, _) async => heard.add(audio),
      save: (audio) async => saved.add(audio),
    );
    addTearDown(controller.close);
    await controller.refresh();
    await controller.importWavBytes(voiceWav(withMetadata: true));
    await controller.useVoice();
    expect(saved, isEmpty);
    await controller.preview('New sample text');
    expect(heard.single, orderedEquals(sample));
    await controller.useVoice();
    expect(saved.single, same(heard.single));
    expect(controller.hasSavedVoice, isTrue);
    expect(controller.hasDraft, isFalse);
  });

  test(
    'a cancelled preview cannot qualify a draft or auto-enable it',
    () async {
      final release = Completer<void>();
      final controller = setup(play: (_, _) => release.future);
      addTearDown(controller.close);
      await controller.refresh();
      await controller.importWavBytes(sample);
      final preview = controller.preview('Private text');
      await controller.stopPreview();
      release.complete();
      await preview;
      expect(controller.previewed, isFalse);
      expect(controller.hasDraft, isTrue);
      await controller.useVoice();
      expect(controller.hasSavedVoice, isFalse);
    },
  );

  test(
    'invalid document bytes are rejected without retaining a draft',
    () async {
      final controller = setup();
      addTearDown(controller.close);
      await controller.refresh();
      await controller.importWavBytes(Uint8List.fromList([1, 2, 3]));
      expect(controller.hasDraft, isFalse);
      expect(controller.isBusy, isFalse);
      expect(controller.error, startsWith('Could not use this WAV.'));
    },
  );

  test('model download only runs on the explicit install action', () async {
    var installed = false;
    var requests = 0;
    final controller = setup(
      checkModel: () async => installed,
      download: (progress) async {
        requests++;
        progress(0.5);
        installed = true;
      },
    );
    addTearDown(controller.close);
    await controller.refresh();
    await controller.importWavBytes(sample);
    expect(requests, 0);
    await controller.installModel();
    expect(requests, 1);
    await controller.installModel();
    expect(requests, 1);
    expect(controller.modelReady, isTrue);
    expect(controller.downloadProgress, isNull);
  });

  test(
    'discard before recording preparation completes never starts the mic',
    () async {
      final preparing = Completer<void>();
      var stopped = 0;
      final controller = setup(
        prepareRecording: () => preparing.future,
        cancelRecording: () async => stopped++,
      );
      addTearDown(controller.close);
      await controller.refresh();
      final recording = controller.startRecording();
      await controller.clearDraft();
      preparing.complete();
      await recording;
      expect(stopped, 1);
      expect(controller.isRecording, isFalse);
      expect(controller.error, isNull);
    },
  );
}
