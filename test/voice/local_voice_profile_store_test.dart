import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  late Directory fixture;
  late Directory root;
  late LocalVoiceProfileStore store;

  setUp(() async {
    fixture = await Directory.current.createTemp('voice-profile-test-');
    root = Directory('${fixture.path}/legacy');
    await root.create();
    store = LocalVoiceProfileStore(rootProvider: () async => root);
  });

  tearDown(() async => fixture.delete(recursive: true));

  Future<LocalVoiceProfile> create({
    String name = 'Synthetic',
    String transcript = '',
    Uint8List? reference,
    VoiceProfileTuning tuning = const VoiceProfileTuning(),
    LocalVoiceProfileStore? instance,
  }) => (instance ?? store).createProfile(
    name: name,
    transcript: transcript,
    reference: reference ?? voiceWav(),
    tuning: tuning,
  );

  Directory library() => Directory('${root.path}/voice-profiles');
  File entry(String id) => File('${library().path}/$id.profile');
  File stage() => File('${library().path}/.profile.pending');

  Future<void> writeHvp1(String id, Map<String, Object?> extra) async {
    await library().create(recursive: true);
    final json = utf8.encode(
      jsonEncode({
        'name': 'Existing',
        'transcript': 'Synthetic fixture.',
        'pace': 1.1,
        'pitchSemitones': -1,
        'pauseScale': 0.75,
        'outputDb': -2,
        ...extra,
      }),
    );
    final header = ByteData(8)
      ..setUint32(0, 0x48565031)
      ..setUint32(4, json.length);
    await entry(
      id,
    ).writeAsBytes([...header.buffer.asUint8List(), ...json, ...voiceWav()]);
  }

  test('legacy HVP1 decodes unchanged and has the default sound', () async {
    final id = 'a' * 32;
    await writeHvp1(id, {});
    final before = await entry(id).readAsBytes();
    final profile = await store.getProfile(id);
    const tuning = VoiceProfileTuning(
      pace: 1.1,
      pitchSemitones: -1,
      pauseScale: 0.75,
      outputDb: -2,
    );
    expect(profile.name, 'Existing');
    expect(profile.transcript, 'Synthetic fixture.');
    expect(profile.tuning, tuning);
    expect(await store.loadReference(id), voiceWav());
    expect(await entry(id).readAsBytes(), before);
  });

  test('HVP1 distinguishes an explicit sound from legacy tuning', () async {
    final legacy = 'a' * 32;
    final styled = 'b' * 32;
    await writeHvp1(legacy, {});
    await writeHvp1(styled, {'sound': 'warm'});
    expect(
      (await store.getProfile(styled)).tuning,
      isNot((await store.getProfile(legacy)).tuning),
    );
  });

  test(
    'HVP1 rejects a present invalid sound without changing the file',
    () async {
      final id = 'a' * 32;
      for (final sound in [null, 1, 'Warm', 'futureSound', []]) {
        await writeHvp1(id, {'sound': sound});
        final before = await entry(id).readAsBytes();
        await expectLater(
          store.getProfile(id),
          failsWith('Could not read the saved voice profile.'),
        );
        expect(await entry(id).readAsBytes(), before);
      }
    },
  );

  test(
    'reopened same-name profiles keep their sound and independent edits',
    () async {
      final reopened = LocalVoiceProfileStore(rootProvider: () async => root);
      final reference = voiceWav(withMetadata: true);
      final profiles = <LocalVoiceProfile>[];
      for (final (sound, wire) in [
        (VoiceProfileSound.neutral, null),
        (VoiceProfileSound.warm, 'warm'),
        (VoiceProfileSound.clear, 'clear'),
        (VoiceProfileSound.softS, 'softS'),
      ]) {
        final tuning = VoiceProfileTuning(
          pace: 1.1,
          pitchSemitones: -1,
          pauseScale: 0.75,
          outputDb: -2,
          sound: sound,
        );
        final saved = await create(reference: reference, tuning: tuning);
        profiles.add(saved);
        final read = await reopened.getProfile(saved.id);
        expect(read.tuning, tuning);
        expect(read.tuning.hashCode, tuning.hashCode);
        final onDisk = await entry(saved.id).readAsBytes();
        final metadataEnd = 8 + ByteData.sublistView(onDisk).getUint32(4);
        final metadata =
            jsonDecode(utf8.decode(onDisk.sublist(8, metadataEnd)))
                as Map<String, dynamic>;
        if (wire == null) {
          expect(metadata, isNot(contains('sound')));
        } else {
          expect(metadata['sound'], wire);
        }
      }
      expect(
        (await reopened.listProfiles()).map((p) => p.id),
        unorderedEquals(profiles.map((p) => p.id)),
      );
      // Duplicate via create: the new entry owns the copied tuning and WAV.
      final original = profiles[1];
      final duplicate = await create(
        reference: await reopened.loadReference(original.id),
        tuning: original.tuning,
      );
      expect(duplicate.id, isNot(original.id));
      expect(
        (await reopened.getProfile(duplicate.id)).tuning.sound,
        VoiceProfileSound.warm,
      );

      final edited = original.tuning.copyWith(sound: VoiceProfileSound.softS);
      expect(edited.copyWith(sound: VoiceProfileSound.warm), original.tuning);
      expect(edited.copyWith(pace: 1).sound, VoiceProfileSound.softS);
      await reopened.updateProfile(
        LocalVoiceProfile(
          id: duplicate.id,
          name: duplicate.name,
          transcript: duplicate.transcript,
          tuning: edited,
        ),
      );
      expect((await store.getProfile(duplicate.id)).tuning, edited);
      expect((await store.getProfile(original.id)).tuning, original.tuning);
      expect(await store.loadReference(duplicate.id), voiceWav());
      expect(await store.loadReference(original.id), voiceWav());
      expect(reference, voiceWav(withMetadata: true));
    },
  );

  test('saves a canonical reference and edits only the metadata', () async {
    final legacy = File('${root.path}/reference.wav');
    final originalLegacy = voiceWav(pcm: [5, 6]);
    await legacy.writeAsBytes(originalLegacy);
    expect(await store.listProfiles(), isEmpty);

    final reference = voiceWav(withMetadata: true);
    final saving = store.createProfile(
      name: 'Original',
      transcript: 'Synthetic café.',
      reference: reference,
      tuning: const VoiceProfileTuning(),
    );
    reference.fillRange(0, reference.length, 0);
    final saved = await saving;
    expect(saved.id, matches(RegExp(r'^[0-9a-f]{32}$')));

    final reopened = LocalVoiceProfileStore(rootProvider: () async => root);
    expect((await reopened.listProfiles()).single.id, saved.id);
    expect((await reopened.getProfile(saved.id)).transcript, 'Synthetic café.');
    expect(await reopened.loadReference(saved.id), voiceWav());

    const tuning = VoiceProfileTuning(pace: 1.1, pitchSemitones: -1);
    await reopened.updateProfile(
      LocalVoiceProfile(
        id: saved.id,
        name: 'Edited',
        transcript: 'Edited script.',
        tuning: tuning,
      ),
    );
    final edited = (await store.listProfiles()).single;
    expect(edited.name, 'Edited');
    expect(edited.transcript, 'Edited script.');
    expect(edited.tuning, tuning);
    expect(await store.loadReference(saved.id), voiceWav());

    await store.deleteProfile(saved.id);
    await reopened.deleteProfile(saved.id);
    await expectLater(
      reopened.getProfile(saved.id),
      failsWith('Could not read the saved voice profile.'),
    );
    expect(await reopened.listProfiles(), isEmpty);
    await expectLater(reopened.loadReference(saved.id), throwsStateError);
    expect(await legacy.readAsBytes(), originalLegacy);
  });

  test('invalid metadata and WAVs cannot replace or create profiles', () async {
    final saved = await create();
    final badMetadata = [
      create(name: ' '),
      create(name: '../private'),
      create(name: 'a\\b'),
      create(name: 'a\u0000b'),
      create(name: 'a' * (LocalVoiceProfileStore.maxNameLength + 1)),
      create(name: 'a${' ' * LocalVoiceProfileStore.maxNameLength}'),
      create(
        transcript: 'é' * (LocalVoiceProfileStore.maxTranscriptLength + 1),
      ),
      create(transcript: String.fromCharCode(0xd800)),
      create(tuning: const VoiceProfileTuning(pace: double.nan)),
      create(reference: voiceWav(channels: 2)),
      // This fits the import byte cap but exceeds the duration limit.
      create(reference: voiceWav(rate: 16000, pcm: Uint8List(30 * 32000 + 2))),
    ];
    await Future.wait(
      badMetadata.map((error) => expectLater(error, throwsFormatException)),
    );
    await expectLater(
      store.updateProfile(
        LocalVoiceProfile(
          id: saved.id,
          name: 'New',
          transcript: '',
          tuning: const VoiceProfileTuning(outputDb: -10),
        ),
      ),
      throwsFormatException,
    );
    expect((await store.listProfiles()).single.name, saved.name);
    expect(await store.loadReference(saved.id), voiceWav());
  });

  test('accepts metadata and PCM at their inclusive limits', () async {
    final name = '名' * LocalVoiceProfileStore.maxNameLength;
    final transcript = '\u0000' * LocalVoiceProfileStore.maxTranscriptLength;
    final pcm = Uint8List(30 * 48000 * 2)..[0] = 123;
    final saved = await create(
      name: name,
      transcript: transcript,
      reference: voiceWav(rate: 48000, pcm: pcm, withMetadata: true),
    );

    final reloaded = await store.getProfile(saved.id);
    expect(reloaded.name, name);
    expect(reloaded.transcript, transcript);
    final wav = await store.loadReference(saved.id);
    expect(wav, hasLength(44 + pcm.length));
    expect(wav[44], pcm[0]);
    expect(await stage().exists(), isFalse);
  });

  test(
    'rejects path-like IDs before consulting the storage provider',
    () async {
      var consulted = false;
      final unavailable = LocalVoiceProfileStore(
        rootProvider: () async {
          consulted = true;
          throw FileSystemException('Private error', root.path);
        },
      );
      for (final id in [
        '../reference.wav',
        '/private',
        'a' * 31 + '\n',
        'A' * 32,
      ]) {
        await expectLater(unavailable.getProfile(id), throwsStateError);
        await expectLater(unavailable.loadReference(id), throwsStateError);
        await expectLater(unavailable.deleteProfile(id), throwsStateError);
        await expectLater(
          unavailable.updateProfile(
            LocalVoiceProfile(
              id: id,
              name: 'Synthetic',
              transcript: '',
              tuning: const VoiceProfileTuning(),
            ),
          ),
          throwsStateError,
        );
      }
      expect(consulted, isFalse);
      await expectLater(
        unavailable.listProfiles(),
        failsWith('Could not read the saved voice profile.'),
      );
      expect(consulted, isTrue);
    },
  );

  test('serializes multiple instances and enforces the shared limit', () async {
    final reopened = LocalVoiceProfileStore(rootProvider: () async => root);
    final limit = LocalVoiceProfileStore.maxProfiles;
    final saves = List.generate(
      limit,
      (i) => create(
        name: 'Synthetic ${i.toString().padLeft(2, '0')}',
        instance: i.isEven ? store : reopened,
      ),
    );
    final overflow = expectLater(
      create(instance: reopened),
      failsWith('The voice profile library is full.'),
    );
    final saved = await Future.wait(saves);
    await overflow;
    expect(saved.map((p) => p.id).toSet(), hasLength(limit));
    expect(
      (await reopened.listProfiles()).map((p) => p.id),
      saved.map((p) => p.id),
    );
    await reopened.deleteProfile(saved.first.id);
    await create();
    expect(await store.listProfiles(), hasLength(limit));
  });

  test(
    'rejects a linked root or linked library without writing through it',
    () async {
      final outside = await Directory('${fixture.path}/outside').create();
      final alias = await Link('${fixture.path}/alias').create(outside.path);
      final linkedRoot = LocalVoiceProfileStore(
        rootProvider: () async => Directory('${alias.path}/'),
      );
      await expectLater(create(instance: linkedRoot), throwsStateError);
      await Link(library().path).create(outside.path);
      await expectLater(create(), throwsStateError);
      expect(await outside.list().toList(), isEmpty);
    },
  );

  test(
    'rejects staging symlinks and clears only abandoned regular staging',
    () async {
      final saved = await create();
      final outside = File('${fixture.path}/private');
      await outside.writeAsString('unrelated synthetic data');
      final alias = await Link(stage().path).create(outside.path);
      final edit = LocalVoiceProfile(
        id: saved.id,
        name: 'Edit',
        transcript: '',
        tuning: const VoiceProfileTuning(),
      );
      await expectLater(
        store.updateProfile(edit),
        failsWith('Could not save the voice profile.'),
      );
      expect(await alias.exists(), isTrue);
      expect(await outside.readAsString(), 'unrelated synthetic data');
      await alias.delete();

      await stage().writeAsString('interrupted write');
      expect((await store.getProfile(saved.id)).name, saved.name);
      expect(await stage().exists(), isFalse);
      expect(await store.loadReference(saved.id), voiceWav());
    },
  );

  test('refuses to read, replace, or delete a linked profile', () async {
    final saved = await create();
    final outside = await entry(saved.id).rename('${fixture.path}/private');
    final original = await outside.readAsBytes();
    final alias = await Link(entry(saved.id).path).create(outside.path);

    await expectLater(store.listProfiles(), throwsStateError);
    await expectLater(store.getProfile(saved.id), throwsStateError);
    await expectLater(
      store.loadReference(saved.id),
      failsWith('Could not load the saved voice reference.'),
    );
    await expectLater(store.updateProfile(saved), throwsStateError);
    await expectLater(
      store.deleteProfile(saved.id),
      failsWith('Could not delete the voice profile.'),
    );
    expect(await alias.exists(), isTrue);
    expect(await outside.readAsBytes(), original);
  });

  test(
    'metadata reads do not consume the WAV, and invalid WAV cannot be edited',
    () async {
      final saved = await create();
      final file = entry(saved.id);
      final bytes = await file.readAsBytes();
      bytes[bytes.length - voiceWav().length] = 0; // Corrupt RIFF marker.
      await file.writeAsBytes(bytes);
      expect((await store.listProfiles()).single.id, saved.id);
      await expectLater(
        store.loadReference(saved.id),
        failsWith('Could not load the saved voice reference.'),
      );
      await expectLater(store.updateProfile(saved), throwsStateError);
      expect(await file.readAsBytes(), bytes);
    },
  );

  test(
    'rejects invalid UTF-8, oversized lengths, and oversized physical files',
    () async {
      final saved = await create(transcript: 'Synthetic only');
      final file = entry(saved.id);
      final original = await file.readAsBytes();
      final invalidUtf8 = Uint8List.fromList(original)..[8] = 0xff;
      await file.writeAsBytes(invalidUtf8);
      await expectLater(
        store.getProfile(saved.id),
        failsWith('Could not read the saved voice profile.'),
      );

      final invalidLength = Uint8List.fromList(original);
      ByteData.sublistView(invalidLength).setUint32(4, 0xffffffff);
      await file.writeAsBytes(invalidLength);
      await expectLater(store.listProfiles(), throwsStateError);

      await file.writeAsBytes(original);
      final handle = await file.open(mode: FileMode.append);
      try {
        await handle.truncate(16 * 1024 * 1024);
      } finally {
        await handle.close();
      }
      await expectLater(store.getProfile(saved.id), throwsStateError);
      await expectLater(store.loadReference(saved.id), throwsStateError);
      expect(await file.length(), 16 * 1024 * 1024);
    },
  );

  test('does not unlink a special file claiming to be a profile', () async {
    await store.listProfiles();
    final id = 'a' * 32;
    final fifo = entry(id);
    expect((await Process.run('mkfifo', [fifo.path])).exitCode, 0);
    await expectLater(
      store.deleteProfile(id),
      failsWith('Could not delete the voice profile.'),
    );
  }, skip: !Platform.isLinux);

  test(
    'does not acknowledge deletion when a profile cannot be looked up',
    () async {
      final saved = await create();
      expect((await Process.run('chmod', ['600', library().path])).exitCode, 0);
      try {
        // A privileged runner bypasses these permissions.
        if (await entry(saved.id).exists()) return;
        await expectLater(
          store.deleteProfile(saved.id),
          failsWith('Could not delete the voice profile.'),
        );
      } finally {
        expect(
          (await Process.run('chmod', ['700', library().path])).exitCode,
          0,
        );
      }
      expect(await store.loadReference(saved.id), voiceWav());
    },
    skip: !Platform.isLinux,
  );
}

Matcher failsWith(String message) => throwsA(
  isA<StateError>().having((error) => error.message, 'message', message),
);
