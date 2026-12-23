import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation_store.dart';

const _profile = '11111111111111111111111111111111';

void main() {
  late Directory root;
  late VoicePronunciationStore store;
  late File committed;
  late File pending;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pronunciation-test-');
    store = VoicePronunciationStore(rootProvider: () async => root);
    committed = File('${root.path}/pronunciation/rules.json');
    pending = File('${root.path}/pronunciation/.rules.pending');
  });
  tearDown(() async => root.delete(recursive: true));

  test('acknowledges saved rules that a fresh store can read', () async {
    expect((await store.load()).rulesFor(), isEmpty);
    final saved = await store.replaceRules([
      VoicePronunciationRule('Acme', 'ack mee'),
    ]);
    expect(saved.rewriteSpeech('Acme'), 'ack mee');
    final reopened = VoicePronunciationStore(rootProvider: () async => root);
    expect((await reopened.load()).rewriteSpeech('Acme'), 'ack mee');
    expect(await committed.exists(), isTrue);
    expect(await pending.exists(), isFalse);
  });

  test(
    'serializes two stores and does not clobber an unrelated scope',
    () async {
      final other = VoicePronunciationStore(rootProvider: () async => root);
      await Future.wait([
        store.replaceRules([VoicePronunciationRule('Acme', 'global')]),
        other.replaceRules([
          VoicePronunciationRule('Acme', 'profile'),
        ], profileId: _profile),
      ]);
      var saved = await store.load();
      expect(saved.rewriteSpeech('Acme'), 'global');
      expect(saved.rewriteSpeech('Acme', profileId: _profile), 'profile');
      await other.replaceRules([], profileId: _profile);
      saved = await store.load();
      expect(saved.rulesFor(profileId: _profile), isEmpty);
      expect(saved.rewriteSpeech('Acme', profileId: _profile), 'global');
    },
  );

  test(
    'does not acknowledge an obstructed save or lose the old rules',
    () async {
      await store.replaceRules([VoicePronunciationRule('Acme', 'old')]);
      final obstruction = await Directory(pending.path).create();
      await expectLater(
        store.replaceRules([VoicePronunciationRule('Acme', 'new')]),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'scrubbed message',
            'Could not save pronunciation rules.',
          ),
        ),
      );
      await obstruction.delete();
      expect((await store.load()).rewriteSpeech('Acme'), 'old');
    },
  );

  test('discards abandoned staging without publishing it', () async {
    await store.replaceRules([VoicePronunciationRule('Acme', 'old')]);
    await pending.writeAsString('unfinished staged data');
    expect((await store.load()).rewriteSpeech('Acme'), 'old');
    expect(await pending.exists(), isFalse);
  });

  test('fails closed on malformed or oversized metadata', () async {
    await committed.create(recursive: true);
    const malformed =
        '{"version":1,"global":[["Acme","one"],["ACME","two"]],"profiles":{}}';
    await committed.writeAsString(malformed);
    await expectLater(store.load(), throwsStateError);
    await expectLater(store.replaceRules([]), throwsStateError);
    expect(await committed.readAsString(), malformed);
    await committed.writeAsBytes(List.filled(200 * 1024, 65));
    await expectLater(store.load(), throwsStateError);
  });

  test('fails closed on traversal scopes or linked files', () async {
    await expectLater(
      store.replaceRules([], profileId: '../escape'),
      throwsA(isA<VoicePronunciationException>()),
    );
    await committed.parent.create();
    final privateFixture = await File(
      '${root.path}/unrelated',
    ).writeAsString('unchanged');
    await Link(committed.path).create(privateFixture.path);
    await expectLater(store.load(), throwsStateError);
    await expectLater(store.replaceRules([]), throwsStateError);
    expect(await privateFixture.readAsString(), 'unchanged');
  });
}
