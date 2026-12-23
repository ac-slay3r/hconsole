import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'local_voice_clone_wav_fixture.dart';

const _key = 'flutter.$localVoiceProfileActiveKey';

class _RecordingEngine implements TtsEngine {
  final texts = <String>[];
  @override
  Future<void> speak(String text) async => texts.add(text);
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _Storage extends InMemorySharedPreferencesStore {
  _Storage() : super.withData({'flutter.voice_tts_engine': 'elevenlabs'});
  ({bool mutate, bool throws})? fail;
  final attempts = <String?>[];

  @override
  Future<bool> setValue(String type, String name, Object value) => name == _key
      ? _commit(value as String, () => super.setValue(type, name, value))
      : super.setValue(type, name, value);

  @override
  Future<bool> remove(String name) => name == _key
      ? _commit(null, () => super.remove(name))
      : super.remove(name);

  Future<bool> _commit(String? value, Future<bool> Function() persist) async {
    attempts.add(value);
    final fault = fail;
    fail = null;
    if (fault == null) return persist();
    if (fault.mutate) await persist();
    if (fault.throws) throw StateError('Lost acknowledgement');
    return false;
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hermes/local_voice_clone');
  late Directory root;
  late VoiceService voice;
  late SharedPreferences prefs;
  late _Storage storage;

  VoiceService open(SharedPreferences preferences) {
    final service = VoiceService(preferences, SecureStorage())
      ..debugVoiceProfileModelInstalled = (() async => true);
    addTearDown(service.dispose);
    return service;
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shared-voice-choice-');
    final prior = SharedPreferencesStorePlatform.instance;
    addTearDown(() async {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = prior;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = storage = _Storage();
    prefs = await SharedPreferences.getInstance();
    voice = open(prefs);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'getNoBackupRoot');
      return root.path;
    });
  });

  Future<LocalVoiceProfile> make(String name) =>
      voice.localVoiceProfiles.createProfile(
        name: name,
        transcript: 'Synthetic words',
        reference: voiceWav(),
        tuning: const VoiceProfileTuning(),
      );

  test(
    'protects all possible shared choices and their private rules until rollback',
    () async {
      final a = await make('A');
      final b = await make('B');
      final c = await make('C');
      final studio = voice.localVoiceProfiles;
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Private token', 'private sound'),
      ], profileId: b.id);
      final rules = File.fromUri(root.uri.resolve('pronunciation/rules.json'));
      final before = await rules.readAsString();

      await studio.useProfile(a.id);
      storage.fail = (mutate: true, throws: false);
      await expectLater(studio.useProfile(b.id), throwsStateError);
      storage.fail = (mutate: false, throws: true);
      await expectLater(studio.useProfile(c.id), throwsStateError);
      expect((await storage.getAll())[_key], b.id);
      expect(prefs.getString(localVoiceProfileActiveKey), c.id);
      expect(studio.activeProfileId, a.id);
      await expectLater(studio.deleteProfile(b.id), throwsStateError);
      expect(await rules.readAsString(), before);

      final local = _RecordingEngine();
      final dispatchedIds = <String>[];
      final reopenedVoice = open(prefs)
        ..debugVoiceProfileTtsFactory = (id) {
          dispatchedIds.add(id);
          return local;
        }
        ..debugTtsFactory = (() => throw StateError('Unexpected provider'));
      final reopened = reopenedVoice.localVoiceProfiles;
      expect(reopened.activeProfileId, a.id);
      await reopenedVoice.toggleReadAloud(
        messageKey: 'acknowledged-a',
        revision: '1',
        markdown: 'Read with A.',
      );
      await pumpEventQueue();
      expect(dispatchedIds, [a.id]);
      expect(local.texts, ['Read with A.']);
      for (final profile in [a, b, c]) {
        await expectLater(reopened.deleteProfile(profile.id), throwsStateError);
        expect(await reopened.loadReference(profile.id), voiceWav());
      }
      expect(await rules.readAsString(), before);
      await reopened.useProfile(a.id);
      expect(storage.attempts, [a.id, b.id, c.id, a.id]);
      expect((await storage.getAll())[_key], a.id);
      await reopened.deleteProfile(b.id);
      await reopened.deleteProfile(c.id);
      expect(await rules.readAsString(), isNot(contains('Private token')));

      SharedPreferences.resetStatic();
      final cold = open(
        await SharedPreferences.getInstance(),
      ).localVoiceProfiles;
      expect(cold.activeProfileId, a.id);
      expect(await cold.loadReference(a.id), voiceWav());
    },
  );

  test(
    'same displayed shared choice rewrites an uncertain backend value',
    () async {
      final a = await make('A');
      final b = await make('B');
      final studio = voice.localVoiceProfiles;
      await studio.useProfile(a.id);
      storage.fail = (mutate: true, throws: false);
      await expectLater(studio.useProfile(b.id), throwsStateError);
      expect(studio.activeProfileId, a.id);
      await studio.useProfile(a.id);
      expect(storage.attempts, [a.id, b.id, a.id]);
      expect((await storage.getAll())[_key], a.id);
    },
  );

  test(
    'first uncertain shared voice keeps inherited Manual off the provider',
    () async {
      final a = await make('A');
      final studio = voice.localVoiceProfiles;
      storage.fail = (mutate: true, throws: true);
      await expectLater(studio.useProfile(a.id), throwsStateError);
      expect((await storage.getAll())[_key], a.id);
      expect(studio.activeProfileId, isNull);

      final provider = _RecordingEngine();
      final legacy = _RecordingEngine();
      var factoryCalls = 0;
      TtsEngine factory() {
        factoryCalls++;
        return provider;
      }

      voice
        ..debugTtsFactory = factory
        ..debugLocalCloneTtsFactory = (() => legacy);
      await voice.toggleReadAloud(
        messageKey: 'uncertain',
        revision: '1',
        markdown: 'Synthetic words.',
      );
      await pumpEventQueue();
      expect(factoryCalls, 0);
      expect(provider.texts, isEmpty);
      expect(legacy.texts, isEmpty);
      expect(voice.readAloud.value.error, isA<LocalCloneReadAloudException>());

      final reopened = open(prefs)..debugTtsFactory = factory;
      expect(reopened.localVoiceProfiles.activeProfileId, isNull);
      await reopened.toggleReadAloud(
        messageKey: 'reopened',
        revision: '1',
        markdown: 'More synthetic words.',
      );
      await pumpEventQueue();
      expect(factoryCalls, 0);
      expect(provider.texts, isEmpty);

      storage.fail = (mutate: false, throws: false);
      await expectLater(
        reopened.localVoiceProfiles.usePreviousVoice(),
        throwsStateError,
      );
      expect((await storage.getAll())[_key], a.id);
      expect(prefs.getString(localVoiceProfileActiveKey), isNull);
      // A retry of the failed read still cannot send text to the provider.
      await reopened.toggleReadAloud(
        messageKey: 'reopened',
        revision: '1',
        markdown: 'More synthetic words.',
      );
      await pumpEventQueue();
      expect(factoryCalls, 0);
      await expectLater(
        reopened.localVoiceProfiles.deleteProfile(a.id),
        throwsStateError,
      );

      await reopened.localVoiceProfiles.usePreviousVoice();
      expect(storage.attempts, [a.id, null, null]);
      expect((await storage.getAll()).containsKey(_key), isFalse);
      await reopened.toggleReadAloud(
        messageKey: 'restored',
        revision: '1',
        markdown: 'Restored words.',
      );
      await pumpEventQueue();
      expect(provider.texts, ['Restored words.']);
    },
  );
}
