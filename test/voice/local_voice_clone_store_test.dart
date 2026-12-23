import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_store.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hermes/local_voice_clone');
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('clone-store-test-');
  });

  tearDown(() async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await dir.delete(recursive: true);
  });

  test(
    'default store uses the Android no-backup root or fails closed',
    () async {
      final calls = <MethodCall>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        return dir.path;
      });
      expect((await LocalVoiceCloneStore().root()).path, dir.path);
      expect(calls.single.method, 'getNoBackupRoot');
      expect(calls.single.arguments, isNull);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => null,
      );
      await expectLater(LocalVoiceCloneStore().root(), throwsStateError);
    },
  );

  test(
    'store saves one reference, atomically replacing it and removing it',
    () async {
      final store = LocalVoiceCloneStore(rootProvider: () async => dir);
      expect(await store.loadReference(), isNull);
      await store.saveReference(voiceWav());
      expect(await store.loadReference(), voiceWav());
      final replacement = voiceWav(rate: 16000);
      await store.saveReference(voiceWav(rate: 16000, withMetadata: true));
      expect(await store.loadReference(), replacement);
      expect(await dir.list().length, 1);
      await store.removeReference();
      await store.removeReference();
      expect(await store.loadReference(), isNull);
      expect(await dir.list().length, 0);
    },
  );

  test('invalid replacement leaves the previous reference unchanged', () async {
    final store = LocalVoiceCloneStore(rootProvider: () async => dir);
    await store.saveReference(voiceWav());
    await expectLater(
      store.saveReference(voiceWav(rate: 12345)),
      throwsFormatException,
    );
    expect(await store.loadReference(), voiceWav());
    expect(await dir.list().length, 1);
  });

  test('a stale staging file is removed without publishing it', () async {
    final store = LocalVoiceCloneStore(rootProvider: () async => dir);
    final staged = File('${dir.path}/.reference.pending');
    await staged.writeAsBytes(voiceWav());
    expect(await store.loadReference(), isNull);
    expect(await staged.exists(), isFalse);
  });

  test('concurrent stores order replacement and removal', () async {
    final a = LocalVoiceCloneStore(rootProvider: () async => dir);
    final b = LocalVoiceCloneStore(rootProvider: () async => dir);
    await Future.wait([
      a.saveReference(voiceWav()),
      b.saveReference(voiceWav(rate: 48000)),
      a.removeReference(),
      b.saveReference(voiceWav(rate: 44100)),
    ]);
    expect(await a.loadReference(), voiceWav(rate: 44100));
    expect(await dir.list().length, 1);
  });
}
