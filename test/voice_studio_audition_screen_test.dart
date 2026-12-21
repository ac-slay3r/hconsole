import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_studio_audition_screen.dart';
import 'package:hermes_android/core/services/voice/device_voice_profile_studio.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/tts_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice/local_voice_clone_wav_fixture.dart';

void main() {
  testWidgets('refused device playback never credits the draft audition', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final wav = voiceWav(
      rate: 16000,
      pcm: List.generate(32000, (i) => i.isEven ? 1500 : -1500),
    );
    var canOwnAudio = true;
    var refuseOnPrepare = false;
    var preparations = 0;
    final players = <_Player>[];
    final playbackErrors = <Object>[];
    var credits = 0;
    var speak = true;
    final studio = DeviceVoiceProfileStudio(
      store: LocalVoiceProfileStore(rootProvider: () async => fail('Not used')),
      selection: LocalVoiceProfileSelection(
        await SharedPreferences.getInstance(),
      ),
      checkModel: () async => true,
      readLegacyReference: () async => null,
      prepareAudio: (isCurrent) async {
        expect(isCurrent(), isTrue);
        preparations++;
        if (refuseOnPrepare) canOwnAudio = false;
      },
      canOwnAudio: () => canOwnAudio,
      synthesize: (_, _, _, _) async => wav,
      playPreview: (engine) async {
        if (speak) {
          try {
            await engine.speak('Local preview');
          } catch (error) {
            playbackErrors.add(error);
            rethrow;
          }
        }
      },
      previewPlaybackFactory: () {
        final player = _Player();
        players.add(player);
        return player;
      },
    );
    try {
      final sample = VoiceAuditionSample(
        reference: wav,
        transcript: 'A reference script.',
        tuning: const VoiceProfileTuning(),
      );
      await _open(
        tester,
        studio,
        saved: () => sample,
        draft: sample,
        onDraftPlayed: () => credits++,
      );
      await tester.tap(find.text('Generate samples'));
      // The real comparison does PCM work in an isolate.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (find.text('Play draft').evaluate().isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(find.text('Play draft'), findsOneWidget);
      expect(preparations, 2);

      refuseOnPrepare = true;
      await tester.tap(find.text('Play draft'));
      await tester.pumpAndSettle();
      expect(preparations, 3);
      expect(players, isEmpty);
      expect(credits, 0);

      canOwnAudio = true;
      refuseOnPrepare = false;
      speak = false;
      await tester.tap(find.text('Play draft'));
      await tester.pumpAndSettle();
      expect(players, isEmpty);
      expect(
        credits,
        0,
        reason: 'a returning wrapper is not playback evidence',
      );

      speak = true;
      await tester.tap(find.text('Play draft'));
      await tester.pumpAndSettle();
      expect(players.single.starts, 1);
      expect(credits, 0, reason: 'player dispatch alone is not completion');
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(credits, 0, reason: 'a cancelled player is not completion');

      await tester.tap(find.text('Play draft'));
      await tester.pumpAndSettle();
      expect(players, hasLength(2));
      expect(players.last.starts, 1);
      expect(players.last.completion.hasListener, isTrue);
      players.last.completion.add(null);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pumpAndSettle();
      expect(playbackErrors, isEmpty);
      expect(players.last.completion.hasListener, isFalse);
      expect(players.last.completion.isClosed, isTrue);
      expect(find.text('Could not play the local sample.'), findsNothing);
      expect(find.text('Stop'), findsNothing);
      expect(credits, 1);
    } finally {
      await studio.close();
    }
  });

  testWidgets('auditions the saved and draft snapshots with the same text', (
    tester,
  ) async {
    final studio = _Studio();
    final savedBytes = Uint8List.fromList([1]);
    final draftBytes = Uint8List.fromList([2]);
    final saved = VoiceAuditionSample(
      reference: savedBytes,
      transcript: 'Saved script',
      tuning: const VoiceProfileTuning(pace: 0.9),
    );
    final draft = VoiceAuditionSample(
      reference: draftBytes,
      transcript: 'Draft script',
      tuning: const VoiceProfileTuning(pitchSemitones: 1),
    );
    draftBytes[0] = 9;
    await _open(tester, studio, saved: () => saved, draft: draft);
    expect(studio.calls, isEmpty);
    for (final label in [
      'Short reply',
      'Question',
      'Paragraph',
      'Names & numbers',
    ]) {
      await tester.tap(find.text(label));
      await tester.pump();
      expect(_text(tester), isNotEmpty);
    }
    await tester.enterText(find.byType(TextField), '  Let’s try 2:35.  ');
    await tester.tap(find.text('Generate samples'));
    await tester.pumpAndSettle();
    expect(
      studio.calls.map(
        (c) => (c.reference.single, c.transcript, c.text, c.tuning),
      ),
      [
        (1, 'Saved script', 'Let’s try 2:35.', saved.tuning),
        (2, 'Draft script', 'Let’s try 2:35.', draft.tuning),
      ],
    );
    expect(studio.plays, isEmpty);
    await tester.tap(find.text('Play saved'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Play draft'));
    await tester.pumpAndSettle();
    expect(studio.plays, [(2, -6), (3, 0)]);
    expect(savedBytes, [1]);
    expect(draftBytes, [9]);
    await tester.enterText(find.byType(TextField), 'Revised');
    await tester.pump();
    expect(find.text('Play saved'), findsNothing);
  });

  testWidgets('Stop revokes pending synthesis before a fresh take', (
    tester,
  ) async {
    final studio = _Studio();
    final old = studio.holdCompare = Completer<VoiceProfileComparison>();
    await _open(tester, studio, draft: _sample(2));
    await tester.tap(find.text('Generate samples'));
    await tester.pump();
    expect(studio.calls, hasLength(1));
    await tester.tap(find.text('Stop'));
    await tester.pump();
    expect(studio.stops, 1);
    await tester.enterText(find.byType(TextField), 'A fresh take');
    await tester.tap(find.text('Generate samples'));
    await tester.pumpAndSettle();
    old.complete(_result(9));
    await tester.pump();
    expect(studio.calls.map((call) => call.reference.single), [1, 1, 2]);
    await tester.tap(find.text('Play saved'));
    await tester.pumpAndSettle();
    expect(studio.plays, [(2, -6)]);
  });

  testWidgets(
    'backgrounding and covering the route retire in-flight playback',
    (tester) async {
      final studio = _Studio();
      final navigator = await _open(tester, studio);
      await tester.tap(find.text('Generate sample'));
      await tester.pumpAndSettle();
      for (final background in [true, false]) {
        final release = studio.holdPlay = Completer<void>();
        await tester.tap(find.text('Play saved'));
        await tester.pump();
        expect(studio.pendingPlays, 1);
        if (background) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
        } else {
          navigator.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Cover')),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
        }
        release.complete();
        await tester.pump();
        expect(studio.plays, isEmpty);
        if (background) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.hidden,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        } else {
          navigator.pop();
        }
        await tester.pumpAndSettle();
        expect(studio.plays, isEmpty);
      }
      await tester.tap(find.text('Play saved'));
      await tester.pumpAndSettle();
      expect(studio.plays, [(2, 0)]);
      expect(studio.stops, 2);
    },
  );

  testWidgets('leaving while the saved reference loads never acquires audio', (
    tester,
  ) async {
    final studio = _Studio();
    final saved = Completer<VoiceAuditionSample>();
    var loads = 0;
    final navigator = await _open(
      tester,
      studio,
      saved: () {
        loads++;
        return saved.future;
      },
    );
    expect(loads, 0);
    await tester.tap(find.text('Generate sample'));
    await tester.pump();
    expect(loads, 1);
    navigator.pop();
    saved.complete(_sample(1));
    await tester.pumpAndSettle();
    expect(studio.calls, isEmpty);
    expect(studio.plays, isEmpty);
    expect(studio.stops, 0);
  });

  testWidgets('failure is local and does not expose private error details', (
    tester,
  ) async {
    final studio = _Studio()..failure = StateError('private/reference.wav');
    await _open(tester, studio, initialText: List.filled(1000, '😀').join());
    expect(_text(tester).length, VoiceStudioAuditionScreen.maxTextLength);
    expect(_text(tester).runes.last, 0x1f600);
    await tester.tap(find.text('Generate sample'));
    await tester.pumpAndSettle();
    expect(find.text('Could not generate the local sample.'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(find.text('Play saved'), findsNothing);
    expect(studio.plays, isEmpty);
  });
}

class _Player implements TtsAudioPlayback {
  final completion = StreamController<void>.broadcast(sync: true);
  int starts = 0;

  @override
  Stream<void> get onComplete => completion.stream;

  @override
  Future<void> playBytes(Uint8List bytes, {required String mimeType}) async {
    starts++;
  }

  @override
  Future<void> playFile(String path) async => fail('Expected in-memory WAV');

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async => unawaited(completion.close());
}

String _text(WidgetTester tester) =>
    tester.widget<TextField>(find.byType(TextField)).controller!.text;

VoiceAuditionSample _sample(int value) => VoiceAuditionSample(
  reference: Uint8List.fromList([value]),
  transcript: 'Script',
  tuning: const VoiceProfileTuning(),
);

Future<NavigatorState> _open(
  WidgetTester tester,
  VoiceProfileStudio studio, {
  FutureOr<VoiceAuditionSample> Function()? saved,
  VoiceAuditionSample? draft,
  String? initialText,
  VoidCallback? onDraftPlayed,
}) async {
  final key = GlobalKey<NavigatorState>();
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpWidget(
    MaterialApp(navigatorKey: key, home: const Scaffold()),
  );
  final navigator = key.currentState!;
  unawaited(
    navigator.push(
      VoiceStudioAuditionScreen.route(
        studio: studio,
        saved: saved ?? () => _sample(1),
        draft: draft,
        initialText: initialText,
        onDraftPlayed: onDraftPlayed,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return navigator;
}

VoiceProfileComparison _result(int reference) {
  final preview = VoiceProfilePreview(
    wav: Uint8List.fromList([reference + 1]),
    metrics: VoiceProfileMetrics(
      durationSeconds: 1,
      pauseSeconds: 0,
      levelDbfs: reference == 1 ? -12 : -18,
    ),
  );
  return VoiceProfileComparison(
    original: preview,
    clone: preview,
    tuned: preview,
    sameWords: false,
  );
}

class _Studio implements VoiceProfileStudio {
  final calls =
      <
        ({
          List<int> reference,
          String transcript,
          String text,
          VoiceProfileTuning tuning,
        })
      >[];
  final plays = <(int, double)>[];
  Completer<VoiceProfileComparison>? holdCompare;
  Completer<void>? holdPlay;
  Object? failure;
  int stops = 0;
  int pendingPlays = 0;

  @override
  Future<VoiceProfileComparison> compare({
    required Uint8List reference,
    required String referenceTranscript,
    required String text,
    required VoiceProfileTuning tuning,
  }) async {
    calls.add((
      reference: reference.toList(),
      transcript: referenceTranscript,
      text: text,
      tuning: tuning,
    ));
    if (failure case final error?) throw error;
    final held = holdCompare;
    holdCompare = null;
    return held == null ? _result(reference.single) : held.future;
  }

  @override
  Future<void> play(Uint8List wav, {double attenuationDb = 0}) async {
    final start = stops;
    final held = holdPlay;
    holdPlay = null;
    pendingPlays++;
    try {
      await held?.future;
      if (stops == start) plays.add((wav.single, attenuationDb));
    } finally {
      pendingPlays--;
    }
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
