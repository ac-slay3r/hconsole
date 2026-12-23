import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_pronunciation_editor.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/read_aloud_session.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_voice_clone_wav_fixture.dart';

void main() {
  testWidgets('revoked Studio preparation cannot stop a new Read Aloud', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues({});
    final voice = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    final studio = voice.localVoiceProfiles;
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('studio-read-owner-'),
    ))!;
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('hermes/local_voice_clone');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final wav = voiceWav(pcm: List.filled(48000, 1500));
    final profile = (await tester.runAsync(
      () =>
          LocalVoiceProfileStore(rootProvider: () async => root).createProfile(
            name: 'Synthetic',
            transcript: '',
            reference: wav,
            tuning: const VoiceProfileTuning(),
          ),
    ))!;
    final oldPreview = _HeldPreviewPlayer();
    final read = _HeldReadAloud();
    await tester.runAsync(
      () => voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Synthetic', 'synthetic fixture'),
      ], profileId: profile.id),
    );
    voice.debugLocalCloneSynthesis = (_, _, _, _) async => wav;
    voice.debugLocalClonePlaybackFactory = () => oldPreview;
    voice.debugTtsFactory = () => read;

    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(ready(), isTrue);
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          home: VoicePronunciationEditor(
            store: voice.voicePronunciationStore,
            profileId: profile.id,
            playPreview: voice.previewVoicePronunciation,
          ),
        ),
      );
      final play = find.text('Play preview');
      await waitFor(() => play.evaluate().isNotEmpty);
      await tester.ensureVisible(play);
      await tester.tap(play.hitTestable());
      await waitFor(() => oldPreview.starts == 1);

      var prepared = false;
      final request = studio.play(wav).then((_) => prepared = true);
      await waitFor(() => oldPreview.stops == 1);
      expect(prepared, isFalse, reason: 'legacy player cleanup is held');
      await studio.stop();
      await voice.toggleReadAloud(
        messageKey: 'chat:replacement',
        revision: 'r1',
        markdown: 'Keep reading this reply.',
      );
      await waitFor(() => read.starts == 1);
      expect(voice.readAloud.value.phase, ReadAloudPhase.playing);
      expect(voice.readAloud.value.messageKey, 'chat:replacement');

      oldPreview.releaseStop.complete();
      await waitFor(() => prepared);
      await request;
      expect(read.stops, 0);
      expect(voice.readAloud.value.phase, ReadAloudPhase.playing);
      expect(voice.readAloud.value.messageKey, 'chat:replacement');
      read.finish.complete();
      await waitFor(() => !voice.readAloud.value.isActive);
    } finally {
      if (!oldPreview.releaseStop.isCompleted) {
        oldPreview.releaseStop.complete();
      }
      if (!read.finish.isCompleted) read.finish.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await voice.dispose();
    }
  });
}

class _HeldPreviewPlayer implements TtsAudioPlayback {
  final releaseStop = Completer<void>();
  int starts = 0;
  int stops = 0;

  @override
  Stream<void> get onComplete => const Stream.empty();

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async =>
      starts++;

  @override
  Future<void> playFile(String path) async =>
      fail('Expected in-memory preview');

  @override
  Future<void> stop() {
    stops++;
    return releaseStop.future;
  }

  @override
  Future<void> dispose() async {}
}

class _HeldReadAloud implements TtsEngine {
  final finish = Completer<void>();
  int starts = 0;
  int stops = 0;

  @override
  Future<void> speak(String text) {
    starts++;
    return finish.future;
  }

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> dispose() async {}
}
