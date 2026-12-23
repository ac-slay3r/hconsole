import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'local_voice_clone_wav_fixture.dart';

const _manualKey = 'voice_saved_profile_manual_read_aloud_v1';

class _Preferences extends InMemorySharedPreferencesStore {
  _Preferences() : super.withData({'flutter.voice_tts_engine': 'elevenlabs'});

  Completer<void>? writeStarted;
  Completer<bool>? acknowledge;
  ({bool mutate, bool throws})? failNextManualWrite;

  Future<bool> _write(String key, Future<bool> Function() write) async {
    if (key != 'flutter.$_manualKey') return write();
    if (acknowledge case final gate?) {
      acknowledge = null;
      writeStarted!.complete();
      if (!await gate.future) return false;
    }
    if (failNextManualWrite case final failure?) {
      failNextManualWrite = null;
      if (failure.mutate) await write();
      if (failure.throws) throw StateError('Lost preference acknowledgement');
      return false;
    }
    return write();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _write(key, () => super.setValue(valueType, key, value));

  @override
  Future<bool> remove(String key) => _write(key, () => super.remove(key));
}

class _AudioSink implements TtsAudioPlayback {
  final _completed = StreamController<void>.broadcast();
  final played = Completer<Uint8List>();

  @override
  Stream<void> get onComplete => _completed.stream;

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    played.complete(bytes);
    _completed.add(null);
  }

  @override
  Future<void> playFile(String path) => throw StateError('Expected bytes');

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() => _completed.close();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hermes/local_voice_clone');
  const manual = PlaybackProfileRoute.manualReadAloud;
  const auto = PlaybackProfileRoute.autoRead;
  const live = PlaybackProfileRoute.liveVoice;
  late Directory root;
  late SharedPreferences prefs;
  late _Preferences storage;
  late VoiceService voice;
  Future<String> Function()? nextRoot;

  setUp(() async {
    nextRoot = null;
    root = await Directory.systemTemp.createTemp('voice-history-selection-');
    addTearDown(() => root.delete(recursive: true));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'getNoBackupRoot');
      final getRoot = nextRoot;
      nextRoot = null;
      if (getRoot != null) return getRoot();
      return root.path;
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final previous = SharedPreferencesStorePlatform.instance;
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = storage = _Preferences();
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = previous;
    });
    prefs = await SharedPreferences.getInstance();
    voice = VoiceService(prefs, SecureStorage());
    voice.debugVoiceProfileModelInstalled = () async => true;
    addTearDown(voice.dispose);
  });

  Future<LocalVoiceProfile> voiceNamed(String name) =>
      voice.localVoiceProfiles.createProfile(
        name: name,
        transcript: 'Original words.',
        reference: voiceWav(),
        tuning: const VoiceProfileTuning(),
      );

  Future<LocalVoiceProfile> take(String id) async {
    final history = voice.voiceProfileHistory;
    return await history.saveReferenceVersion(
      parentId: id,
      title: 'Alternative take',
      transcript: 'Updated words.',
      reference: voiceWav(pcm: [9, 12]),
      tuning: const VoiceProfileTuning(pauseScale: 1.3),
    );
  }

  Future<bool> use(
    String voiceId,
    String entryId, {
    bool Function()? isCurrent,
  }) async => voice.useVoiceProfileHistoryEntry(
    voiceId,
    entryId,
    isCurrent: isCurrent ?? () => true,
  );

  test(
    'saving history leaves all routes intact; explicit use and rollback only change Manual',
    () async {
      final parent = await voiceNamed('Synthetic voice');
      final other = await voiceNamed('Other voice');
      await voice.localVoiceProfiles.useProfile(parent.id);
      expect(await voice.setDefaultPlaybackProfile(manual, other.id), isTrue);
      expect(await voice.setDefaultPlaybackProfile(auto, parent.id), isTrue);
      expect(await voice.setDefaultPlaybackProfile(live, other.id), isTrue);
      expect(await voice.setUseLocalProfileForAutoRead(true), isTrue);
      expect(await voice.setUseLocalProfileForLiveVoice(true), isTrue);
      final before = await storage.getAll();

      final earlier = await take(parent.id);
      final history = voice.voiceProfileHistory;
      final LocalVoiceProfile later = await history.saveStyle(
        parentId: parent.id,
        sourceId: earlier.id,
        style: VoiceProfileStyle.calm,
        tuning: const VoiceProfileTuning(pace: 0.9),
      );
      expect(await storage.getAll(), before);
      expect(voice.localVoiceProfiles.activeProfileId, parent.id);
      expect(await use(other.id, later.id), isFalse);
      expect(await use(parent.id, later.id, isCurrent: () => false), isFalse);
      expect(await storage.getAll(), before);

      expect(await use(parent.id, later.id), isTrue);
      expect(voice.defaultPlaybackProfileId(manual), later.id);
      // Chat's existing picker resolves the selected label via the studio list.
      final choices = await voice.localVoiceProfiles.listProfiles();
      expect(
        choices.singleWhere((profile) => profile.id == later.id).name,
        'Synthetic voice · Calm',
      );
      expect(await use(parent.id, earlier.id), isTrue);
      expect(voice.defaultPlaybackProfileId(manual), earlier.id);
      SharedPreferences.resetStatic();
      final restarted = VoiceService(
        await SharedPreferences.getInstance(),
        SecureStorage(),
      );
      addTearDown(restarted.dispose);
      expect(restarted.defaultPlaybackProfileId(manual), earlier.id);
      expect(
        await restarted.localVoiceProfiles.loadReference(earlier.id),
        voiceWav(pcm: [9, 12]),
      );
      expect(restarted.defaultPlaybackProfileId(auto), parent.id);
      expect(restarted.defaultPlaybackProfileId(live), other.id);
      expect(restarted.useLocalProfileForAutoRead, isTrue);
      expect(restarted.useLocalProfileForLiveVoice, isTrue);
      expect(await use(parent.id, parent.id), isTrue);
      expect(voice.defaultPlaybackProfileId(manual), parent.id);
    },
  );

  test(
    'Manual Read Aloud uses an explicitly selected snapshot through the existing local player',
    () async {
      final parent = await voiceNamed('Synthetic voice');
      final version = await take(parent.id);
      expect(await use(parent.id, version.id), isTrue);
      final audio = _AudioSink();
      final rendered = voiceWav(pcm: List.filled(48000, 1));
      var providerCalls = 0;
      final reads = <(String?, Uint8List)>[];
      voice.debugTtsFactory = () {
        providerCalls++;
        throw StateError('Expected on-device playback');
      };
      voice.debugLocalClonePlaybackFactory = () => audio;
      voice.debugLocalCloneSynthesis = (id, reference, _, _) async {
        reads.add((id, reference));
        return rendered;
      };

      await voice.toggleReadAloud(
        messageKey: 'history-playback',
        revision: '1',
        markdown: 'Synthetic text.',
      );
      expect(
        await audio.played.future.timeout(const Duration(seconds: 5)),
        isNotEmpty,
      );
      expect(reads.single.$1, version.id);
      expect(reads.single.$2, voiceWav(pcm: [9, 12]));
      expect(providerCalls, 0);
    },
  );

  test('a second Manual choice cannot overtake reference validation', () async {
    final parent = await voiceNamed('Synthetic voice');
    final version = await take(parent.id);
    expect(await voice.setDefaultPlaybackProfile(manual, parent.id), isTrue);
    final started = Completer<void>();
    final release = Completer<String>();
    nextRoot = () {
      started.complete();
      return release.future;
    };
    final selecting = use(parent.id, version.id);
    await started.future;
    final competing = await voice.setDefaultPlaybackProfile(manual, null);
    release.complete(root.path);
    expect(await selecting, isTrue);
    expect(competing, isFalse);
    expect(voice.defaultPlaybackProfileId(manual), version.id);
  });

  test('deletion cannot overtake a pending route acknowledgement', () async {
    final parent = await voiceNamed('Synthetic voice');
    final version = await take(parent.id);
    final gate = storage.acknowledge = Completer<bool>();
    storage.writeStarted = Completer<void>();
    final selecting = use(parent.id, version.id);
    await storage.writeStarted!.future;
    final deletion = expectLater(
      voice.localVoiceProfiles.deleteProfile(version.id),
      throwsStateError,
    );
    gate.complete(true);
    expect(await selecting, isTrue);
    await deletion;
    expect(
      await voice.localVoiceProfiles.loadReference(version.id),
      voiceWav(pcm: [9, 12]),
    );
  });

  Future<VoiceService> reopen() async {
    SharedPreferences.resetStatic();
    final reopened = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(reopened.dispose);
    return reopened;
  }

  Future<Object?> storedManualId() async =>
      (await storage.getAll())['flutter.$_manualKey'];

  for (final throws in [false, true]) {
    test(
      'Manual rollback repairs a mutated backend (throws=$throws)',
      () async {
        final parent = await voiceNamed('Synthetic voice');
        final snapshot = await take(parent.id);
        expect(await use(parent.id, parent.id), isTrue);
        expect(await voice.setDefaultPlaybackProfile(auto, parent.id), isTrue);
        expect(
          await voice.setDefaultPlaybackProfile(live, snapshot.id),
          isTrue,
        );
        expect(await voice.setUseLocalProfileForAutoRead(true), isTrue);
        final before = await storage.getAll();

        storage.failNextManualWrite = (mutate: true, throws: throws);
        expect(await use(parent.id, snapshot.id), isFalse);
        expect(await storedManualId(), snapshot.id);
        expect(voice.defaultPlaybackProfileId(manual), parent.id);

        final recreated = VoiceService(prefs, SecureStorage());
        addTearDown(recreated.dispose);
        expect(recreated.defaultPlaybackProfileId(manual), parent.id);
        expect(
          await recreated.useVoiceProfileHistoryEntry(
            parent.id,
            parent.id,
            isCurrent: () => true,
          ),
          isTrue,
        );
        expect(await storage.getAll(), before);
        final reopened = await reopen();
        expect(reopened.defaultPlaybackProfileId(manual), parent.id);
        expect(reopened.defaultPlaybackProfileId(auto), parent.id);
        expect(reopened.defaultPlaybackProfileId(live), snapshot.id);
        expect(reopened.useLocalProfileForAutoRead, isTrue);
        expect(reopened.useLocalProfileForLiveVoice, isFalse);
      },
    );

    test(
      'consecutive failed choices retain all candidates (throws=$throws)',
      () async {
        final parent = await voiceNamed('Synthetic voice');
        final persisted = await take(parent.id);
        final otherCandidate = await take(parent.id);
        final unrelated = await take(parent.id);
        expect(await use(parent.id, parent.id), isTrue);
        storage.failNextManualWrite = (mutate: true, throws: throws);
        expect(await use(parent.id, persisted.id), isFalse);
        storage.failNextManualWrite = (mutate: false, throws: !throws);
        expect(await use(parent.id, otherCandidate.id), isFalse);
        expect(prefs.getString(_manualKey), otherCandidate.id);
        expect(await storedManualId(), persisted.id);

        final recreated = VoiceService(prefs, SecureStorage());
        addTearDown(recreated.dispose);
        expect(recreated.defaultPlaybackProfileId(manual), parent.id);
        for (final entry in [persisted, otherCandidate]) {
          await expectLater(
            recreated.localVoiceProfiles.deleteProfile(entry.id),
            throwsStateError,
          );
          expect(
            await recreated.localVoiceProfiles.loadReference(entry.id),
            voiceWav(pcm: [9, 12]),
          );
        }
        await recreated.localVoiceProfiles.deleteProfile(unrelated.id);
        expect(await use(parent.id, parent.id), isTrue);
        expect(await storedManualId(), parent.id);
        final reopened = await reopen();
        expect(reopened.defaultPlaybackProfileId(manual), parent.id);
        for (final entry in [persisted, otherCandidate]) {
          await recreated.localVoiceProfiles.deleteProfile(entry.id);
        }
        expect(
          (await reopened.localVoiceProfiles.listProfiles()).map((p) => p.id),
          [parent.id],
        );
        expect(
          await reopened.localVoiceProfiles.loadReference(parent.id),
          voiceWav(),
        );
      },
    );
  }

  test(
    'an unacknowledged first Manual choice does not use standard speech',
    () async {
      final parent = await voiceNamed('Synthetic voice');
      final snapshot = await take(parent.id);
      storage.failNextManualWrite = (mutate: true, throws: true);
      expect(await use(parent.id, snapshot.id), isFalse);
      expect(await storedManualId(), snapshot.id);
      final recreated = VoiceService(prefs, SecureStorage());
      addTearDown(recreated.dispose);
      var providerCalls = 0;
      var localCalls = 0;
      recreated.debugTtsFactory = () {
        providerCalls++;
        throw StateError('No standard speech while Manual choice is uncertain');
      };
      recreated.debugLocalCloneSynthesis = (_, _, _, _) async {
        localCalls++;
        return voiceWav();
      };
      await recreated.toggleReadAloud(
        messageKey: 'ambiguous-manual',
        revision: '1',
        markdown: 'Synthetic text.',
      );
      await pumpEventQueue();
      expect(providerCalls, 0);
      expect(localCalls, 0);
      expect(await recreated.setDefaultPlaybackProfile(manual, null), isTrue);
      expect(await storedManualId(), isNull);
      await recreated.toggleReadAloud(
        messageKey: 'repaired-manual',
        revision: '1',
        markdown: 'Synthetic text.',
      );
      await pumpEventQueue();
      expect(providerCalls, 1);
      final reopened = await reopen();
      expect(reopened.defaultPlaybackProfileId(manual), isNull);
      await recreated.localVoiceProfiles.deleteProfile(snapshot.id);
      expect(
        (await reopened.localVoiceProfiles.listProfiles()).map((p) => p.id),
        [parent.id],
      );
    },
  );

  test('a failed Manual clear retains the acknowledged profile', () async {
    final parent = await voiceNamed('Synthetic voice');
    final snapshot = await take(parent.id);
    expect(await use(parent.id, snapshot.id), isTrue);
    storage.failNextManualWrite = (mutate: true, throws: false);
    expect(await voice.setDefaultPlaybackProfile(manual, null), isFalse);
    expect(await storedManualId(), isNull);
    final recreated = VoiceService(prefs, SecureStorage());
    addTearDown(recreated.dispose);
    expect(recreated.defaultPlaybackProfileId(manual), snapshot.id);
    await expectLater(
      recreated.localVoiceProfiles.deleteProfile(snapshot.id),
      throwsStateError,
    );
    expect(await use(parent.id, snapshot.id), isTrue);
    expect(await storedManualId(), snapshot.id);
    expect((await reopen()).defaultPlaybackProfileId(manual), snapshot.id);
  });

  test(
    'blocked parent deletion leaves pronunciation intact; deleting a version removes only its scope',
    () async {
      final parent = await voiceNamed('Synthetic voice');
      final snapshot = await take(parent.id);
      final rules = voice.voicePronunciationStore;
      await rules.replaceRules([
        VoicePronunciationRule('Original', 'original sound'),
      ], profileId: parent.id);
      await rules.replaceRules([
        VoicePronunciationRule('Alternative', 'alternative sound'),
      ], profileId: snapshot.id);
      final ruleFile = File('${root.path}/pronunciation/rules.json');
      final before = await ruleFile.readAsString();
      await expectLater(
        voice.localVoiceProfiles.deleteProfile(parent.id),
        throwsStateError,
      );
      expect(await ruleFile.readAsString(), before);
      final block = await Directory(
        '${root.path}/pronunciation/.rules.pending',
      ).create();
      await expectLater(
        voice.localVoiceProfiles.deleteProfile(snapshot.id),
        throwsStateError,
      );
      await block.delete();
      expect(
        await voice.localVoiceProfiles.loadReference(snapshot.id),
        voiceWav(pcm: [9, 12]),
      );
      expect(await ruleFile.readAsString(), before);
      await voice.localVoiceProfiles.deleteProfile(snapshot.id);
      expect(await ruleFile.readAsString(), isNot(contains(snapshot.id)));
      expect(await ruleFile.readAsString(), contains(parent.id));
      await expectLater(
        rules.replaceRules([], profileId: snapshot.id),
        throwsStateError,
      );
    },
  );
}
