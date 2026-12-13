import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/local_voice_profiles_screen.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/model_download.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/hermes_ui.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice/local_voice_clone_wav_fixture.dart';

class _CloneFixture {
  _CloneFixture({this.installed = false, this.saved = false, this.selected});

  bool installed;
  bool saved;
  final bool Function()? selected;
  bool failRemoval = false;
  int removals = 0;
  int installs = 0;
  int downloadCancels = 0;
  late void Function(double) progress;
  Completer<void> download = Completer<void>();
  Completer<void>? checkGate;
  late final controller = LocalVoiceCloneController(
    checkModel: () async {
      await checkGate?.future;
      return installed;
    },
    downloadModel: (onProgress) async {
      installs++;
      progress = onProgress;
      await download.future;
    },
    cancelModelInstall: () => downloadCancels++,
    checkSavedVoice: () async => saved,
    isVoiceSelected: selected,
    saveVoice: (_) async => fail('The studio replaced the old clone'),
    deleteVoice: () async {
      removals++;
      if (failRemoval) throw StateError('/private/reference.wav');
      saved = false;
    },
    record: () async => fail('The legacy controller recorded audio'),
    finishRecording: () async => fail('The legacy controller recorded audio'),
    playPreview: (_, _) async => fail('The legacy controller played audio'),
    cancelPreview: () async {},
    closeRecorder: () async {},
  );
}

class _Studio implements VoiceProfileStudio {
  final profiles = <LocalVoiceProfile>[];
  final references = <String, Uint8List>{};
  bool unreadableLibrary = false;
  @override
  String? activeProfileId;
  final played = <Uint8List>[];
  final attenuation = <double>[];
  final updates = <bool>[];
  final comparisons = <VoiceProfileTuning>[];
  final original = Uint8List.fromList([1, 11]);
  final clone = Uint8List.fromList([2, 22]);
  final tuned = Uint8List.fromList([3, 33]);
  final legacy = Uint8List.fromList([4, 44]);
  Completer<VoiceProfileComparison>? compareGate;
  Completer<void>? startGate;
  int starts = 0;
  int cancels = 0;
  int stops = 0;
  int deletes = 0;
  int legacyReads = 0;
  int _serial = 0;

  VoiceProfileComparison result({bool sameWords = false}) =>
      VoiceProfileComparison(
        original: _preview(original, -10, 0.5),
        clone: _preview(clone, -4, 0.2),
        tuned: _preview(tuned, -7, 0.2),
        sameWords: sameWords,
      );

  VoiceProfilePreview _preview(Uint8List wav, double level, double pause) =>
      VoiceProfilePreview(
        wav: wav,
        metrics: VoiceProfileMetrics(
          durationSeconds: 2.5,
          pauseSeconds: pause,
          levelDbfs: level,
          medianPitchHz: 150,
          lowPitchHz: 100,
          highPitchHz: 200,
          scriptWordsPerMinute: 123,
        ),
      );

  @override
  Future<bool> modelInstalled() async => true;
  @override
  Future<List<LocalVoiceProfile>> listProfiles() async {
    if (unreadableLibrary) throw StateError('unreadable profile');
    return [...profiles];
  }

  @override
  Future<Uint8List> loadReference(String id) async => references[id]!;
  @override
  Future<Uint8List?> loadExistingCloneReference() async {
    legacyReads++;
    return legacy;
  }

  @override
  Future<LocalVoiceProfile> createProfile({
    required String name,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) async {
    final profile = LocalVoiceProfile(
      id: '${++_serial}',
      name: name,
      transcript: transcript,
      tuning: tuning,
    );
    profiles.add(profile);
    references[profile.id] = reference;
    return profile;
  }

  @override
  Future<void> updateProfile(
    LocalVoiceProfile profile, {
    bool applyToActive = false,
  }) async {
    updates.add(applyToActive);
    profiles[profiles.indexWhere((p) => p.id == profile.id)] = profile;
  }

  @override
  Future<void> deleteProfile(String id) async {
    deletes++;
    profiles.removeWhere((p) => p.id == id);
    references.remove(id);
  }

  @override
  Future<void> useProfile(String id) async => activeProfileId = id;
  @override
  Future<void> usePreviousVoice() async => activeProfileId = null;
  @override
  Future<void> startRecording() async {
    starts++;
    await startGate?.future;
  }

  @override
  Future<Uint8List?> stopRecording() async => original;
  @override
  Future<void> cancelRecording() async => cancels++;
  @override
  Future<VoiceProfileComparison> compare({
    required Uint8List reference,
    required String referenceTranscript,
    required String text,
    required VoiceProfileTuning tuning,
  }) async {
    comparisons.add(tuning);
    return compareGate?.future ??
        result(sameWords: referenceTranscript == text);
  }

  @override
  Future<void> play(Uint8List wav, {double attenuationDb = 0}) async {
    played.add(wav);
    attenuation.add(attenuationDb);
  }

  @override
  Future<void> stop() async => stops++;
}

Future<void> _open(
  WidgetTester tester,
  _Studio studio, {
  LocalVoiceCloneController? cloneController,
  VoiceService? replyVoice,
  Future<Uint8List?> Function()? pickWav,
  double textScale = 1,
  bool settle = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: Strings.localizationsDelegates,
      supportedLocales: Strings.supportedLocales,
      theme: AppTheme.fromId('dark'),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => LocalVoiceProfilesScreen(
                  studio: studio,
                  cloneController: cloneController,
                  replyVoice: replyVoice,
                  pickWav: pickWav,
                ),
              ),
            ),
            child: const Text('Open profiles'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, 'Open profiles', settle: settle);
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    final page = find.byWidgetPredicate(
      (widget) =>
          widget is ListView &&
          (widget.key == const ValueKey('voice-profiles-editor') ||
              widget.key == const ValueKey('voice-profiles-library')),
    );
    final scrollable = find
        .descendant(of: page, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    position.jumpTo(0);
    await tester.pump();
    for (var i = 0; i < 40 && finder.evaluate().isEmpty; i++) {
      final next = (position.pixels + 160).clamp(0.0, position.maxScrollExtent);
      if (next == position.pixels) break;
      position.jumpTo(next);
      await tester.pump();
    }
  }
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pump();
}

Future<void> _tap(
  WidgetTester tester,
  String label, {
  bool settle = true,
}) async {
  final finder = find.text(label);
  await _reveal(tester, finder);
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder.hitTestable());
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Future<void> _enter(WidgetTester tester, String key, String value) async {
  final finder = find.byKey(ValueKey(key));
  await _reveal(tester, finder);
  await tester.enterText(finder, value);
  FocusManager.instance.primaryFocus?.unfocus();
  await tester.pumpAndSettle();
}

Future<bool> _primaryEnabled(WidgetTester tester, String label) async {
  await _reveal(tester, find.text(label));
  return tester
          .widget<HermesPrimaryButton>(
            find.ancestor(
              of: find.text(label),
              matching: find.byType(HermesPrimaryButton),
            ),
          )
          .onTap !=
      null;
}

void _hide(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
}

void _resume(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

void main() {
  testWidgets(
    'Auto Read and Live Voice opt-ins are acknowledged independently',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final voice = VoiceService(prefs, SecureStorage());
      addTearDown(voice.dispose);
      final studio = _Studio()..activeProfileId = 'saved-profile';
      await _open(tester, studio, replyVoice: voice);
      await _tap(tester, 'Use profile for Auto Read');
      expect(voice.useLocalProfileForAutoRead, isTrue);
      expect(voice.useLocalProfileForLiveVoice, isFalse);
      await _tap(tester, 'Use profile for Live Voice replies');
      expect(voice.useLocalProfileForLiveVoice, isTrue);
      expect(voice.useLocalProfileForAutoRead, isTrue);
      await _tap(tester, 'Use profile for Auto Read');
      expect(voice.useLocalProfileForAutoRead, isFalse);
      expect(voice.useLocalProfileForLiveVoice, isTrue);
      expect(studio.activeProfileId, 'saved-profile');
      await tester.pumpWidget(const SizedBox.shrink());
      final reopened = VoiceService(prefs, SecureStorage());
      addTearDown(reopened.dispose);
      expect(reopened.useLocalProfileForAutoRead, isFalse);
      expect(reopened.useLocalProfileForLiveVoice, isTrue);
    },
  );

  testWidgets('model download is opt-in, shows progress and retries failure', (
    tester,
  ) async {
    final clone = _CloneFixture();
    addTearDown(clone.controller.close);
    final studio = _Studio();
    await _open(tester, studio, cloneController: clone.controller);
    expect(clone.installs, 0);
    expect(await _primaryEnabled(tester, 'New profile'), isFalse);
    await _tap(tester, 'Download model', settle: false);
    expect(clone.installs, 1);
    clone.progress(.42);
    await tester.pump();
    expect(find.text('42%'), findsOneWidget);
    expect(await _primaryEnabled(tester, 'New profile'), isFalse);
    clone.download.completeError(StateError('/sensitive/local/path'));
    await tester.pumpAndSettle();
    expect(find.textContaining('/sensitive/local/path'), findsNothing);
    clone.download = Completer<void>();
    await _tap(tester, 'Retry download', settle: false);
    expect(clone.installs, 2);
    clone.installed = true;
    clone.download.complete();
    await tester.pumpAndSettle();
    expect(find.text('Model ready'), findsOneWidget);
    await _tap(tester, 'New profile');
    expect(find.text('Record my voice').hitTestable(), findsOneWidget);
    expect(studio.starts, 0);
  });

  testWidgets('reopening My Voices recovers after a shared model check', (
    tester,
  ) async {
    final check = Completer<void>();
    final clone = _CloneFixture(installed: true)..checkGate = check;
    addTearDown(clone.controller.close);
    await _open(
      tester,
      _Studio(),
      cloneController: clone.controller,
      settle: false,
    );
    await tester.pump(const Duration(milliseconds: 350));
    expect(clone.controller.isBusy, isTrue);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Open profiles');
    expect(find.text('Checking for the voice model…'), findsOneWidget);
    check.complete();
    await tester.pumpAndSettle();
    expect(find.text('Model ready'), findsOneWidget);
    expect(await _primaryEnabled(tester, 'New profile'), isTrue);
  });

  testWidgets('Cancel download waits for cleanup before retry is allowed', (
    tester,
  ) async {
    final clone = _CloneFixture();
    addTearDown(clone.controller.close);
    await _open(tester, _Studio(), cloneController: clone.controller);
    await _tap(tester, 'Download model', settle: false);
    final retiredProgress = clone.progress;
    clone.progress(.9);
    await tester.pump();
    await _tap(tester, 'Cancel download', settle: false);
    expect(clone.downloadCancels, 1);
    expect(find.text('Canceling download…'), findsOneWidget);
    clone.progress(.97);
    await tester.pump();
    expect(find.text('97%'), findsNothing);
    expect(find.text('Retry download'), findsNothing);
    expect(await _primaryEnabled(tester, 'New profile'), isFalse);

    clone.download.completeError(const ModelDownloadCancelled());
    await tester.pumpAndSettle();
    await _reveal(tester, find.text('Model download canceled.'));
    expect(clone.controller.isBusy, isFalse);
    expect(clone.controller.error, isNull);
    expect(find.text('Model ready'), findsNothing);
    retiredProgress(.61);
    await tester.pump();
    expect(find.text('61%'), findsNothing);
    clone.download = Completer<void>();
    await _tap(tester, 'Retry download', settle: false);
    expect(clone.installs, 2);
    retiredProgress(.77);
    await tester.pump();
    expect(find.text('77%'), findsNothing);
    clone.installed = true;
    clone.download.complete();
    await tester.pumpAndSettle();
    expect(await _primaryEnabled(tester, 'New profile'), isTrue);
    expect(clone.downloadCancels, 1);
  });

  testWidgets('activating a draft cannot create or update a saved profile', (
    tester,
  ) async {
    final studio = _Studio();
    await _open(tester, studio);
    await _tap(tester, 'New profile');
    await _enter(tester, 'voice-profile-name', 'Saved but not active');
    await _tap(tester, 'Import Clone My Voice reference');
    await _tap(tester, 'Compare voices');
    await _tap(tester, 'Use for Read Aloud');
    expect(studio.profiles, isEmpty);
    expect(studio.activeProfileId, isNull);

    await _tap(tester, 'Save preset');
    final profile = studio.profiles.single;
    expect(studio.activeProfileId, isNull);
    await _enter(tester, 'voice-profile-name', 'Unsaved name');
    await _tap(tester, 'Use for Read Aloud');
    expect(studio.profiles.single.name, profile.name);
    expect(studio.activeProfileId, isNull);
    await _tap(tester, 'Save preset');
    expect(studio.activeProfileId, isNull);

    await _tap(tester, 'Use for Read Aloud');
    expect(studio.activeProfileId, profile.id);
    expect(studio.profiles.single.name, 'Unsaved name');
    expect(studio.updates, [false]);
  });

  testWidgets('legacy clone is preserved, restored and separately removable', (
    tester,
  ) async {
    final studio = _Studio();
    final clone = _CloneFixture(
      installed: true,
      saved: true,
      selected: () => studio.activeProfileId == null,
    );
    addTearDown(clone.controller.close);
    await _open(tester, studio, cloneController: clone.controller);
    await _reveal(tester, find.text('Your voice is used for Chat Read Aloud.'));
    await _tap(tester, 'New profile');
    expect(studio.legacyReads, 0);
    expect(studio.profiles, isEmpty);
    await _enter(tester, 'voice-profile-name', 'Keeps the original');
    await _tap(tester, 'Import Clone My Voice reference');
    expect(studio.legacyReads, 1);
    await _tap(tester, 'Compare voices');
    await _tap(tester, 'Save preset');
    final profile = studio.profiles.single;
    expect(studio.activeProfileId, isNull);
    expect(clone.saved, isTrue);
    expect(clone.removals, 0);
    expect(studio.references[profile.id], orderedEquals(studio.legacy));
    expect(studio.references[profile.id], isNot(same(studio.legacy)));
    await _tap(tester, 'Use for Read Aloud');
    expect(studio.activeProfileId, profile.id);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Use previous voice');
    expect(studio.activeProfileId, isNull);
    await _reveal(tester, find.text('Your voice is used for Chat Read Aloud.'));
    await _tap(tester, 'Use for Read Aloud');

    await _tap(tester, 'Remove saved clone');
    await _tap(tester, 'Keep voice');
    expect(clone.removals, 0);
    clone.failRemoval = true;
    await _tap(tester, 'Remove saved clone');
    await tester.tap(find.text('Remove saved clone').hitTestable().last);
    await tester.pumpAndSettle();
    expect(clone.removals, 1);
    expect(clone.saved, isTrue);
    await _reveal(tester, find.text('Couldn’t remove your voice. Try again.'));
    expect(find.textContaining('/private/reference.wav'), findsNothing);
    expect(
      find.textContaining('Couldn’t check for the voice model'),
      findsNothing,
    );
    clone.failRemoval = false;
    await _tap(tester, 'Remove saved clone');
    await tester.tap(find.text('Remove saved clone').hitTestable().last);
    await tester.pumpAndSettle();
    expect(clone.removals, 2);
    expect(clone.saved, isFalse);
    expect(studio.activeProfileId, profile.id);
    expect(studio.profiles.single, profile);
    expect(studio.references[profile.id], orderedEquals(studio.legacy));
  });

  testWidgets('an unreadable library does not trap the active selection', (
    tester,
  ) async {
    final studio = _Studio()
      ..activeProfileId = 'unreadable'
      ..unreadableLibrary = true;
    await _open(tester, studio);
    expect(
      find.text('Couldn’t load voice profiles. Try again.'),
      findsOneWidget,
    );
    await _tap(tester, 'Use previous voice');
    expect(studio.activeProfileId, isNull);
    expect(
      find.text('Couldn’t load voice profiles. Try again.'),
      findsOneWidget,
    );
    expect(find.text('Use previous voice'), findsNothing);
  });

  test('pause metric label qualifies the cutoff in both catalogs', () {
    expect(
      lookupStrings(const Locale('en')).localVoiceProfilesPauseTime,
      'Internal pauses ≥120 ms (s)',
    );
    expect(
      lookupStrings(const Locale('es')).localVoiceProfilesPauseTime,
      'Pausas internas ≥120 ms (s)',
    );
  });

  testWidgets(
    'plays the exact three buffers and gates a changed preset on fresh comparison',
    (tester) async {
      final studio = _Studio();
      await _open(tester, studio);
      expect(find.text('My Voices'), findsOneWidget);
      await _tap(tester, 'New profile');
      await _enter(tester, 'voice-profile-name', 'Studio voice');
      await _tap(tester, 'Import Clone My Voice reference');
      await _enter(
        tester,
        'voice-profile-transcript',
        'Different original words',
      );
      await _tap(tester, 'Compare voices');
      expect(
        find.text('Different words. Script-matched WPM is not shown.'),
        findsOneWidget,
      );
      expect(find.textContaining('123'), findsNothing);
      await _reveal(tester, find.text('Internal pauses ≥120 ms (s)'));
      await _tap(tester, 'Original');
      await _tap(tester, 'Clone');
      await _tap(tester, 'Tuned');
      expect(studio.played, [
        same(studio.original),
        same(studio.clone),
        same(studio.tuned),
      ]);
      expect(studio.attenuation, [0, 0, 0]);
      await _tap(tester, 'Match preview levels');
      await _tap(tester, 'Clone');
      expect(studio.played.last, same(studio.clone));
      expect(studio.attenuation.last, -6);
      expect(find.text('Try longer pauses'), findsNothing);
      await _tap(tester, 'Use the original words');
      await _tap(tester, 'Compare voices');
      await _tap(tester, 'Try longer pauses');
      final pauses = find.byKey(const ValueKey('voice-profile-pause'));
      await _reveal(tester, pauses);
      expect(tester.widget<Slider>(pauses).value, VoiceProfileTuning.maxPause);
      expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
      final pace = find.byKey(const ValueKey('voice-profile-pace'));
      await _reveal(tester, pace);
      tester.widget<Slider>(pace).onChanged!(1.15);
      await tester.pumpAndSettle();
      expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
      await _tap(tester, 'Reset to neutral');
      await _reveal(tester, pace);
      expect(tester.widget<Slider>(pace).value, 1);
      expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
      await _tap(tester, 'Compare voices');
      await _tap(tester, 'Save preset');
      expect(studio.profiles.single.name, 'Studio voice');
      expect(studio.references.values.single, orderedEquals(studio.legacy));
      expect(studio.references.values.single, isNot(same(studio.legacy)));
      expect(studio.activeProfileId, isNull);
    },
  );

  testWidgets('active tuning is explicit and its reference stays immutable', (
    tester,
  ) async {
    final studio = _Studio();
    final old = await studio.createProfile(
      name: 'Original name',
      transcript: 'A different line',
      reference: studio.legacy,
      tuning: const VoiceProfileTuning(),
    );
    await studio.useProfile(old.id);
    await _open(tester, studio);
    final delete = find.text('Delete profile');
    await _reveal(tester, delete);
    expect(
      tester
          .widget<HermesSecondaryButton>(
            find.ancestor(
              of: delete,
              matching: find.byType(HermesSecondaryButton),
            ),
          )
          .onTap,
      isNull,
    );
    expect(find.textContaining('use the previous voice first'), findsOneWidget);
    await _tap(tester, 'Edit or rename');
    expect(find.text('Record my voice'), findsNothing);
    await _enter(tester, 'voice-profile-name', 'Renamed');
    await _tap(tester, 'Save preset');
    expect(studio.updates, [false]);
    final slider = find.byKey(const ValueKey('voice-profile-pitch'));
    await _reveal(tester, slider);
    tester.widget<Slider>(slider).onChanged!(1);
    await tester.pumpAndSettle();
    const apply = 'Apply tuning to active profile';
    expect(await _primaryEnabled(tester, apply), isFalse);
    await _tap(tester, 'Compare voices');
    await _enter(tester, 'voice-profile-audition', 'New audition');
    expect(await _primaryEnabled(tester, apply), isFalse);
    await _tap(tester, 'Compare voices');
    await _tap(tester, apply);
    expect(studio.updates, [false, true]);
    expect(studio.profiles.single.tuning.pitchSemitones, 1);
    expect(studio.references[old.id], same(studio.legacy));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Use previous voice');
    expect(studio.activeProfileId, isNull);
    await _tap(tester, 'Delete profile');
    expect(studio.deletes, 0);
    await _tap(tester, 'Cancel');
    expect(studio.deletes, 0);
    await _tap(tester, 'Delete profile');
    await tester.tap(find.text('Delete profile').hitTestable().last);
    await tester.pumpAndSettle();
    expect(studio.deletes, 1);
    expect(studio.profiles, isEmpty);
  });

  testWidgets(
    'guided capture compares and activates on a narrow scaled screen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final studio = _Studio();
      await _open(tester, studio, textScale: 2);
      await _tap(tester, 'New profile');
      await _enter(tester, 'voice-profile-name', 'Guided voice');
      await _tap(tester, 'Record my voice');
      await _tap(tester, 'Cancel');
      expect(studio.cancels, 1);
      expect(find.text('Reference ready'), findsNothing);
      await _tap(tester, 'Record my voice');
      await _tap(tester, 'Stop recording');
      await _tap(tester, 'I read the guided line');
      await _tap(tester, 'Compare voices');
      final wpm = find.text('Script-matched words per minute');
      await _reveal(tester, wpm);
      expect(find.text('123'), findsNWidgets(3));
      await _tap(tester, 'Save preset');
      expect(studio.activeProfileId, isNull);
      await _tap(tester, 'Use for Read Aloud');
      final profile = studio.profiles.single;
      expect(studio.activeProfileId, profile.id);
      expect(studio.references[profile.id], orderedEquals(studio.original));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await _tap(tester, 'Duplicate profile');
      expect(studio.profiles.last.name, 'Copy of Guided voice');
      expect(
        studio.references[studio.profiles.last.id],
        orderedEquals(studio.original),
      );
      expect(studio.activeProfileId, profile.id);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Stop fences a held comparison and background cancels capture', (
    tester,
  ) async {
    final studio = _Studio()..compareGate = Completer<VoiceProfileComparison>();
    await _open(tester, studio);
    await _tap(tester, 'New profile');
    await _enter(tester, 'voice-profile-name', 'Held voice');
    await _tap(tester, 'Import Clone My Voice reference');
    await _tap(tester, 'Compare voices', settle: false);
    await _tap(tester, 'Stop preview', settle: false);
    studio.compareGate!.complete(studio.result());
    await tester.pumpAndSettle();
    expect(find.text('Tuned'), findsNothing);
    expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
    expect(studio.stops, greaterThan(0));
    studio.startGate = Completer<void>();
    await _tap(tester, 'Record my voice', settle: false);
    expect(studio.starts, 1);
    _hide(tester);
    await tester.pump();
    expect(studio.cancels, greaterThan(0));
    studio.startGate!.complete();
    _resume(tester);
    await tester.pumpAndSettle();
    expect(find.text('Stop recording'), findsNothing);
  });

  testWidgets('the private picker survives background but not editor Back', (
    tester,
  ) async {
    const channel = MethodChannel('hermes/local_voice_clone_picker');
    var gate = Completer<Uint8List?>();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) {
      expect(call.method, 'pickWavBytes');
      return gate.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final studio = _Studio();
    await _open(tester, studio);
    await _tap(tester, 'New profile');
    await _tap(tester, 'Import WAV', settle: false);
    _hide(tester);
    await tester.pump();
    gate.complete(voiceWav(pcm: [8, 0]));
    _resume(tester);
    await tester.pumpAndSettle();
    expect(find.text('Reference ready'), findsOneWidget);
    gate = Completer<Uint8List?>();
    await _tap(tester, 'Import WAV', settle: false);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    gate.complete(voiceWav(pcm: [9, 0]));
    await tester.pumpAndSettle();
    expect(find.text('My Voices'), findsOneWidget);
    await _tap(tester, 'New profile');
    expect(find.text('Reference ready'), findsNothing);
  });
}
