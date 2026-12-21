import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/services/voice/device_voice_profile_studio.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_synth.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LocalVoiceProfileStore store;
  late LocalVoiceProfile previous;
  late LocalVoiceProfile next;
  late LocalVoiceProfileSelection selection;
  final wav = voiceWav(
    rate: 16000,
    pcm: List.generate(32000, (i) => i.isEven ? 150 : 20),
  );

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('voice-preview-fence-');
    addTearDown(() => root.delete(recursive: true));
    store = LocalVoiceProfileStore(rootProvider: () async => root);
    Future<LocalVoiceProfile> draft() => store.createProfile(
      name: 'Synthetic',
      transcript: 'Test words.',
      reference: wav,
      tuning: const VoiceProfileTuning(),
    );
    previous = await draft();
    next = await draft();
    SharedPreferences.setMockInitialValues({
      localVoiceProfileActiveKey: previous.id,
    });
    selection = LocalVoiceProfileSelection(
      await SharedPreferences.getInstance(),
    );
  });

  for (final action in ['stop', 'switch', 'restore', 'apply']) {
    test('$action fences a preview held before native playback', () async {
      final reached = Completer<void>();
      final release = Completer<void>();
      var preparations = 0;
      var played = 0;
      final studio = DeviceVoiceProfileStudio(
        store: store,
        selection: selection,
        checkModel: () async => true,
        readLegacyReference: () async => null,
        prepareAudio: (isCurrent) async {
          expect(isCurrent(), isTrue);
          if (++preparations != 1) return;
          reached.complete();
          await release.future;
        },
        canOwnAudio: () => true,
        synthesize: (_, _, _, _) async => wav,
        playPreview: (_) async {
          played++;
        },
      );
      addTearDown(studio.close);
      final preview = studio.play(wav);
      await reached.future;
      expect(played, 0);
      try {
        switch (action) {
          case 'stop':
            await studio.stop();
            expect(selection.id, previous.id);
          case 'switch':
            await studio.useProfile(next.id);
            expect(selection.id, next.id);
          case 'restore':
            await studio.usePreviousVoice();
            expect(selection.id, isNull);
          case 'apply':
            const tuning = VoiceProfileTuning(pace: 1.1);
            await studio.updateProfile(
              LocalVoiceProfile(
                id: previous.id,
                name: previous.name,
                transcript: previous.transcript,
                tuning: tuning,
              ),
              applyToActive: true,
            );
            expect((await store.getProfile(previous.id)).tuning, tuning);
        }
      } finally {
        release.complete();
        await preview;
      }
      expect(played, 0, reason: 'a superseded preview must not start');
      await studio.play(wav);
      expect(played, 1, reason: 'a new explicit preview can still start');
    });
  }

  test(
    'a switch rejects a late comparison result that was already synthesizing',
    () async {
      final reached = Completer<void>();
      final release = Completer<void>();
      final studio = DeviceVoiceProfileStudio(
        store: store,
        selection: selection,
        checkModel: () async => true,
        readLegacyReference: () async => null,
        prepareAudio: (isCurrent) async => expect(isCurrent(), isTrue),
        canOwnAudio: () => true,
        synthesize: (_, _, _, _) async {
          reached.complete();
          await release.future;
          return wav;
        },
        playPreview: (_) async => fail('Comparison must not autoplay'),
      );
      addTearDown(studio.close);
      final comparison = studio.compare(
        reference: wav,
        referenceTranscript: 'Test words.',
        text: 'Test words.',
        tuning: const VoiceProfileTuning(),
      );
      final assertion = expectLater(
        comparison,
        throwsA(isA<LocalVoiceCloneSynthesisCancelled>()),
      );
      try {
        await reached.future;
        await studio.useProfile(next.id);
        expect(selection.id, next.id);
      } finally {
        release.complete();
      }
      await assertion;
    },
  );
}
