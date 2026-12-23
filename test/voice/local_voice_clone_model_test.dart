import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_model.dart';
import 'package:hermes_android/core/services/voice/model_download.dart';

void main() {
  test('cancel before install starts leaves no staging directory', () async {
    final parent = await Directory.systemTemp.createTemp('pocket-cancel-');
    addTearDown(() => parent.delete(recursive: true));
    final root = Directory('${parent.path}/missing');
    final model = LocalVoiceCloneModel(root);
    final install = model.install();
    expect(identical(install, model.install()), isTrue);
    model.cancelInstall();
    await expectLater(install, throwsA(isA<ModelDownloadCancelled>()));
    expect(await root.exists(), isFalse);
  });

  test(
    'readiness never downloads or creates a missing model directory',
    () async {
      final parent = await Directory.systemTemp.createTemp('pocket-test-');
      addTearDown(() => parent.delete(recursive: true));
      final root = Directory('${parent.path}/missing');
      final model = LocalVoiceCloneModel(root);
      expect(await model.installed, isFalse);
      await expectLater(model.requireInstalled(), throwsStateError);
      expect(await root.exists(), isFalse);
    },
  );
}
