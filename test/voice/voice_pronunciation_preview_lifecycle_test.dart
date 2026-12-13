import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_pronunciation_editor.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_voice_clone_wav_fixture.dart';

class _Playback implements TtsAudioPlayback, RateAwareTtsAudioPlayback {
  _Playback({required bool holdRate})
    : allowRate = holdRate ? Completer<void>() : null;

  final _completion = StreamController<void>.broadcast();
  final Completer<void>? allowRate;
  bool rateEntered = false;
  int plays = 0;
  int stops = 0;
  int disposals = 0;

  @override
  Future<void> setPlaybackRate(double rate) {
    rateEntered = true;
    return allowRate?.future ?? Future<void>.value();
  }

  @override
  Stream<void> get onComplete => _completion.stream;

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    expect(mimeType, 'audio/wav');
    plays++;
  }

  @override
  Future<void> playFile(String path) async => fail('Expected in-memory audio');

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> dispose() async {
    disposals++;
    await _completion.close();
  }
}

void main() {
  testWidgets('pronunciation preview belongs only to the foreground editor', (
    tester,
  ) async {
    final binding = tester.binding;
    void lifecycle(AppLifecycleState state) =>
        binding.handleAppLifecycleStateChanged(state);
    lifecycle(AppLifecycleState.resumed);
    addTearDown(() => lifecycle(AppLifecycleState.resumed));
    await binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => binding.setSurfaceSize(null));

    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('pronunciation-preview-test-'),
    ))!;
    addTearDown(() => root.delete(recursive: true));
    const rootChannel = MethodChannel('hermes/local_voice_clone');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(rootChannel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(rootChannel, null));

    SharedPreferences.setMockInitialValues({});
    final voice = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    final wav = voiceWav(pcm: List.filled(48000, 1));
    final profileId = await tester.runAsync(() async {
      final store = LocalVoiceProfileStore(rootProvider: () async => root);
      final profile = await store.createProfile(
        name: 'Synthetic',
        reference: wav,
        transcript: '',
        tuning: const VoiceProfileTuning(),
      );
      await voice.voicePronunciationStore.replaceRules([
        VoicePronunciationRule('Synthetic', 'synthetic fixture'),
      ], profileId: profile.id);
      return profile.id;
    });
    final clips = <Completer<Uint8List>>[];
    final players = <_Playback>[];
    var providerCalls = 0;
    var holdRate = true;
    voice.debugTtsFactory = () {
      providerCalls++;
      throw StateError('Unexpected provider');
    };
    voice.debugLocalClonePlaybackFactory = () {
      final player = _Playback(holdRate: holdRate);
      players.add(player);
      return player;
    };
    voice.debugLocalCloneSynthesis = (id, reference, text, cancelled) {
      expect(id, profileId);
      expect(text, 'synthetic fixture');
      final clip = Completer<Uint8List>();
      clips.add(clip);
      return clip.future;
    };

    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        navigatorKey: navigator,
        home: const Scaffold(body: Text('Home')),
      ),
    );
    unawaited(
      navigator.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) => VoicePronunciationEditor(
            store: voice.voicePronunciationStore,
            profileId: profileId,
            playPreview: voice.previewVoicePronunciation,
          ),
        ),
      ),
    );

    Future<void> waitFor(bool Function() ready, String reason) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(ready(), isTrue, reason: reason);
    }

    final play = find.text('Play preview');
    final stop = find.text('Stop preview');
    Future<Completer<Uint8List>> start() async {
      final previous = clips.length;
      await tester.pump();
      await tester.ensureVisible(play);
      await tester.tap(play.hitTestable());
      await waitFor(
        () => clips.length > previous,
        'Preview reached local synthesis',
      );
      return clips.last;
    }

    try {
      await waitFor(
        () => find.text('Add pronunciation rule').evaluate().isNotEmpty,
        'The editor loaded its rules',
      );
      await tester.scrollUntilVisible(
        play,
        100,
        scrollable: find
            .descendant(
              of: find.byKey(const ValueKey('voice-pronunciation-list')),
              matching: find.byType(Scrollable),
            )
            .first,
      );

      final first = await start();
      first.complete(wav);
      await waitFor(
        () => players.any((p) => p.rateEntered),
        'Player entered rate setup',
      );
      final ratePlayer = players.single;
      // Queue the rate continuation before the cancellation listener can run.
      // Dispatch must still consult the synchronously revoked ownership.
      ratePlayer.allowRate!.complete();
      lifecycle(AppLifecycleState.inactive);
      await tester.pump();
      expect(
        ratePlayer.plays,
        0,
        reason: 'Inactive revokes audio during rate setup',
      );
      expect(ratePlayer.stops, 1);
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();

      holdRate = false;
      final synthesis = await start();
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.paused);
      expect(binding.lifecycleState, AppLifecycleState.paused);
      expect(find.byType(VoicePronunciationEditor), findsOneWidget);
      synthesis.complete(wav);
      await tester.pump();
      expect(
        players.fold(0, (total, p) => total + p.plays),
        0,
        reason: 'Synthesis released before resume must not dispatch audio',
      );
      expect(players, hasLength(1));

      lifecycle(AppLifecycleState.hidden);
      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      final resumed = await start();
      resumed.complete(wav);
      await waitFor(() => players.last.plays == 1, 'The fresh audition plays');
      final resumedPlayer = players.last;
      expect(
        ratePlayer.stops,
        1,
        reason: 'The stale request does not stop the new player',
      );
      expect(resumedPlayer.stops, 0);
      await tester.tap(stop.hitTestable());
      await waitFor(
        () => resumedPlayer.disposals == 1,
        'Stop retires the active player',
      );
      expect(resumedPlayer.stops, 1);

      final back = await start();
      back.complete(wav);
      await waitFor(
        () => players.length == 3 && players.last.plays == 1,
        'Audition starts before Back',
      );
      final backPlayer = players.last;
      await binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Home'), findsOneWidget);
      expect(backPlayer.stops, 1);
      expect(backPlayer.disposals, 1);
      expect(providerCalls, 0);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await voice.dispose();
    }
  });
}
