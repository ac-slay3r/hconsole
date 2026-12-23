import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  late Directory root;
  late LocalVoiceProfileStore store;
  LocalVoiceProfileStore reopen() =>
      LocalVoiceProfileStore(rootProvider: () async => root);
  File entry(String id) => File('${root.path}/voice-profiles/$id.profile');

  setUp(() async {
    root = await Directory.systemTemp.createTemp('voice-version-test-');
    addTearDown(() => root.delete(recursive: true));
    store = reopen();
  });

  test(
    'reference versions survive reopen without rewriting legacy bytes',
    () async {
      final parentId = 'a' * 32;
      final originalWav = voiceWav(pcm: [5, 6]);
      final legacyClone = File('${root.path}/reference.wav');
      await legacyClone.writeAsBytes(originalWav);
      final metadata = utf8.encode(
        jsonEncode({
          'name': 'Legacy voice',
          'transcript': 'The original words.',
          'pace': 1,
          'pitchSemitones': 0,
          'pauseScale': 1,
          'outputDb': 0,
          'unknownLegacyField': 'Retain these bytes exactly.',
        }),
      );
      final header = ByteData(8)
        ..setUint32(0, 0x48565031)
        ..setUint32(4, metadata.length);
      final legacyBytes = [
        ...header.buffer.asUint8List(),
        ...metadata,
        ...originalWav,
      ];
      final legacyProfile = entry(parentId);
      await legacyProfile.create(recursive: true);
      await legacyProfile.writeAsBytes(legacyBytes);

      final variant = voiceWav(pcm: [11, 12], withMetadata: true);
      const tuning = VoiceProfileTuning(
        pace: 1.1,
        sound: VoiceProfileSound.warm,
      );
      final LocalVoiceProfile saved = await store.saveReferenceVersion(
        parentId: parentId,
        title: 'Second take',
        transcript: 'The updated script.',
        reference: variant,
        tuning: tuning,
      );

      final reopened = reopen();
      final List<LocalVoiceProfile> versions = await reopened.listVersions(
        parentId,
      );
      expect(versions.single.id, saved.id);
      expect(saved.id, isNot(parentId));
      expect(versions.single.name, 'Second take');
      expect(versions.single.transcript, 'The updated script.');
      expect(versions.single.tuning, tuning);
      expect(await reopened.loadReference(saved.id), voiceWav(pcm: [11, 12]));
      expect(await reopened.loadReference(parentId), originalWav);
      expect(await legacyProfile.readAsBytes(), legacyBytes);
      expect(await legacyClone.readAsBytes(), originalWav);
      expect((await reopened.listProfiles()).single.id, parentId);
    },
  );

  Future<LocalVoiceProfile> create() => store.createProfile(
    name: 'Synthetic voice',
    transcript: '',
    reference: voiceWav(),
    tuning: const VoiceProfileTuning(),
  );

  Future<LocalVoiceProfile> save(
    LocalVoiceProfile parent, {
    String title = 'Second take',
    LocalVoiceProfileStore? using,
  }) => (using ?? store).saveReferenceVersion(
    parentId: parent.id,
    title: title,
    transcript: '',
    reference: voiceWav(pcm: [7, 8]),
    tuning: const VoiceProfileTuning(),
  );

  test(
    'named styles retain the exact source reference and full tuning',
    () async {
      final parent = await create();
      final reference = await save(parent);
      const tuning = VoiceProfileTuning(
        pace: 0.9,
        pitchSemitones: -1,
        pauseScale: 1.2,
        outputDb: -2,
        sound: VoiceProfileSound.softS,
      );
      final style = await store.saveStyle(
        parentId: parent.id,
        sourceId: reference.id,
        style: VoiceProfileStyle.narrator,
        tuning: tuning,
      );
      final other = reopen();
      final read = await other.getProfile(style.id);
      expect(read.tuning, tuning);
      expect(read.name, 'Narrator');
      expect(read.version?.style, VoiceProfileStyle.narrator);
      expect(read.version?.parentId, parent.id);
      expect(read.version?.savedAt, style.version?.savedAt);
      final custom = await store.saveStyle(
        parentId: parent.id,
        style: VoiceProfileStyle.custom,
        customTitle: '  Late night  ',
        tuning: tuning,
      );
      expect((await other.getProfile(custom.id)).name, 'Late night');
      await expectLater(
        store.saveStyle(
          parentId: parent.id,
          style: VoiceProfileStyle.custom,
          customTitle:
              'Wrong\u202e'
              'order',
          tuning: tuning,
        ),
        throwsFormatException,
      );
      final unrelated = await create();
      await expectLater(
        store.saveStyle(
          parentId: parent.id,
          sourceId: unrelated.id,
          style: VoiceProfileStyle.calm,
          tuning: tuning,
        ),
        throwsStateError,
      );
      expect(await other.listVersions(parent.id), hasLength(3));
      expect(
        await other.loadReference(style.id),
        await other.loadReference(reference.id),
      );
      expect(
        await other.loadReference(reference.id),
        isNot(await other.loadReference(parent.id)),
      );
    },
  );

  test(
    'the parent cannot be removed while it has immutable snapshots',
    () async {
      final parent = await create();
      final snapshot = await save(parent);
      final original = await entry(parent.id).readAsBytes();
      final version = await File(
        '${root.path}/voice-profiles/${snapshot.id}.version',
      ).readAsBytes();
      await expectLater(store.updateProfile(snapshot), throwsStateError);
      await expectLater(store.deleteProfile(parent.id), throwsStateError);
      expect(await entry(parent.id).readAsBytes(), original);
      expect(
        await File(
          '${root.path}/voice-profiles/${snapshot.id}.version',
        ).readAsBytes(),
        version,
      );
      await reopen().deleteProfile(snapshot.id);
      expect(await store.listVersions(parent.id), isEmpty);
      await store.deleteProfile(parent.id);
      expect(await reopen().listProfiles(), isEmpty);
      await expectLater(save(parent), throwsStateError);
    },
  );

  test(
    'failed save preserves committed files and an abandoned stage is recovered',
    () async {
      final parent = await create();
      final saved = await save(parent);
      final dir = Directory('${root.path}/voice-profiles');
      final stage = File('${dir.path}/.profile.pending');
      final before = {
        for (final file in dir.listSync().whereType<File>())
          file.path: await file.readAsBytes(),
      };
      final obstruction = await Directory(stage.path).create();
      await expectLater(save(parent), throwsStateError);
      await obstruction.delete();
      await stage.writeAsString('interrupted unpublished file');
      final reopened = reopen();
      expect((await reopened.listVersions(parent.id)).single.id, saved.id);
      expect(await stage.exists(), isFalse);
      expect({
        for (final file in dir.listSync().whereType<File>())
          file.path: await file.readAsBytes(),
      }, before);
      await save(parent, using: reopened);
      expect(await reopened.listVersions(parent.id), hasLength(2));
    },
  );

  test(
    'concurrent saves across stores enforce per-voice and library caps',
    () async {
      final other = reopen();
      final counts = LocalVoiceProfileStore.maxVersionsPerVoice;
      final parents = await Future.wait(List.generate(4, (_) => create()));
      final saves = <Future<LocalVoiceProfile>>[];
      for (final parent in parents.take(3)) {
        for (var i = 0; i < counts; i++) {
          saves.add(save(parent, using: i.isEven ? store : other));
        }
        if (parent == parents.first) {
          await expectLater(save(parent), throwsStateError);
        }
      }
      final stored = await Future.wait(saves);
      expect(
        stored.map((version) => version.id).toSet(),
        hasLength(LocalVoiceProfileStore.maxVersions),
      );
      await expectLater(save(parents.last), throwsStateError);
      expect(await other.listVersions(parents.last.id), isEmpty);
      await other.deleteProfile(stored.first.id);
      await save(parents.last);
      expect(await other.listVersions(parents.last.id), hasLength(1));
    },
  );
}
