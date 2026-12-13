import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('hermes/local_voice_clone');
  late Directory root;
  late VoiceService voice;
  late SharedPreferences prefs;
  final wav = voiceWav(pcm: List.filled(48000, 1));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('voice-rule-removal-');
    addTearDown(() => root.delete(recursive: true));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      expect(call.method, 'getNoBackupRoot');
      return root.path;
    });
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    voice = VoiceService(prefs, SecureStorage());
    addTearDown(voice.dispose);
  });

  Future<LocalVoiceProfile> createProfile() =>
      voice.localVoiceProfiles.createProfile(
        name: 'Synthetic profile',
        transcript: 'Synthetic reference words.',
        reference: wav,
        tuning: const VoiceProfileTuning(),
      );

  File rulesFile() =>
      File.fromUri(root.uri.resolve('pronunciation/rules.json'));

  test(
    'studio deletion removes the private scope on disk and frees its slot',
    () async {
      final removed = await createProfile();
      final dictionary = voice.voicePronunciationStore;
      await dictionary.replaceRules([
        VoicePronunciationRule('Global token', 'global sound'),
      ]);
      await dictionary.replaceRules([
        VoicePronunciationRule('Private token', 'private sound'),
      ], profileId: removed.id);
      final survivors = <LocalVoiceProfile>[];
      for (var i = 1; i < VoicePronunciationDictionary.maxProfileScopes; i++) {
        final profile = await createProfile();
        survivors.add(profile);
        await dictionary.replaceRules([
          VoicePronunciationRule('Shared token', 'surviving sound'),
        ], profileId: profile.id);
      }
      expect(await rulesFile().readAsString(), contains(removed.id));
      expect(await rulesFile().readAsString(), contains('Private token'));

      await voice.localVoiceProfiles.deleteProfile(removed.id);

      final reopened = VoiceService(prefs, SecureStorage());
      addTearDown(reopened.dispose);
      final saved = await reopened.voicePronunciationStore.load();
      expect(saved.rulesFor(profileId: removed.id), isEmpty);
      final raw = await rulesFile().readAsString();
      expect(raw, isNot(contains(removed.id)));
      expect(raw, isNot(contains('Private token')));
      expect(raw, isNot(contains('private sound')));
      expect(saved.rewriteSpeech('Global token'), 'global sound');
      for (final profile in survivors) {
        expect(
          saved.rewriteSpeech('Shared token', profileId: profile.id),
          'surviving sound',
        );
      }
      expect(
        (await reopened.localVoiceProfiles.listProfiles()).map((p) => p.id),
        unorderedEquals(survivors.map((p) => p.id)),
      );
      final replacement = await createProfile();
      await reopened.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Replacement token', 'replacement sound'),
      ], profileId: replacement.id);
    },
  );

  test(
    'failed scope cleanup leaves the profile and rules available to retry',
    () async {
      final profile = await createProfile();
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Private token', 'private sound'),
      ], profileId: profile.id);
      final saved = await rulesFile().readAsString();
      final obstruction = await Directory.fromUri(
        root.uri.resolve('pronunciation/.rules.pending'),
      ).create();

      await expectLater(
        voice.localVoiceProfiles.deleteProfile(profile.id),
        throwsStateError,
      );
      expect(await rulesFile().readAsString(), saved);
      expect(await voice.localVoiceProfiles.loadReference(profile.id), wav);

      await obstruction.delete();
      await voice.localVoiceProfiles.deleteProfile(profile.id);
      expect(await voice.localVoiceProfiles.listProfiles(), isEmpty);
      expect(await rulesFile().readAsString(), isNot(contains(profile.id)));
    },
  );

  test(
    'a stale editor cannot restore a scope while its profile is being deleted',
    () async {
      final profile = await createProfile();
      final reopened = VoiceService(prefs, SecureStorage());
      addTearDown(reopened.dispose);
      final editor = reopened.voicePronunciationStore;
      await editor.replaceRules([
        VoicePronunciationRule('First token', 'first sound'),
      ], profileId: profile.id);

      final deletion = voice.localVoiceProfiles.deleteProfile(profile.id);
      final staleSave = expectLater(
        editor.replaceRules([
          VoicePronunciationRule('Stale token', 'stale sound'),
        ], profileId: profile.id),
        throwsStateError,
      );
      await deletion;
      await staleSave;

      expect((await editor.load()).rulesFor(profileId: profile.id), isEmpty);
      expect(await rulesFile().readAsString(), isNot(contains('Stale token')));
      expect(await voice.localVoiceProfiles.listProfiles(), isEmpty);
    },
  );
}
