import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show Endian;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/local_voice_profiles_screen.dart';
import 'package:hermes_android/core/screens/voice_pronunciation_editor.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/device_voice_profile_studio.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_selection.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile_store.dart';
import 'package:hermes_android/core/services/voice/model_download.dart';

import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/hermes_ui.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'voice/local_voice_clone_wav_fixture.dart';

class _SharedChoiceStorage extends InMemorySharedPreferencesStore {
  _SharedChoiceStorage() : super.withData({});

  static const key = 'flutter.$localVoiceProfileActiveKey';
  bool fail = false;
  final sharedWrites = <Object>[];

  @override
  Future<bool> setValue(String type, String name, Object value) async {
    final saved = await super.setValue(type, name, value);
    if (name != key) return saved;
    sharedWrites.add(value);
    if (!fail) return saved;
    fail = false;
    return false;
  }
}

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
  Future<void> Function(String)? onUse;
  Future<void> Function()? onRestore;
  final profiles = <LocalVoiceProfile>[];
  final references = <String, Uint8List>{};
  bool unreadableLibrary = false;
  @override
  String? activeProfileId;
  final played = <Uint8List>[];
  final attenuation = <double>[];
  final updates = <bool>[];
  final comparisons = <VoiceProfileTuning>[];
  final comparisonCalls =
      <({Uint8List reference, String transcript, String text})>[];
  final original = Uint8List.fromList([1, 11]);
  final clone = Uint8List.fromList([2, 22]);
  final tuned = Uint8List.fromList([3, 33]);
  final legacy = Uint8List.fromList([4, 44]);
  Completer<VoiceProfileComparison>? compareGate;
  VoiceProfileComparison Function(Uint8List)? comparisonForReference;
  Completer<void>? startGate;
  Uint8List? recordedWav;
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
          speechSeconds: identical(wav, original) ? 1.9 : 1.5,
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
  Future<void> useProfile(String id) async {
    await onUse?.call(id);
    activeProfileId = id;
  }

  @override
  Future<void> usePreviousVoice() async {
    await onRestore?.call();
    activeProfileId = null;
  }

  @override
  Future<void> startRecording() async {
    starts++;
    await startGate?.future;
  }

  @override
  Future<Uint8List?> stopRecording() async => recordedWav ?? original;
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
    comparisonCalls.add((
      reference: reference,
      transcript: referenceTranscript,
      text: text,
    ));
    return compareGate?.future ??
        comparisonForReference?.call(reference) ??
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

class _VersionStudio extends _Studio implements VoiceProfileHistory {
  @override
  Future<List<LocalVoiceProfile>> listVersions(String parentId) async =>
      profiles.where((p) => p.version?.parentId == parentId).toList();

  @override
  Future<LocalVoiceProfile> saveReferenceVersion({
    required String parentId,
    required String title,
    required String transcript,
    required Uint8List reference,
    required VoiceProfileTuning tuning,
  }) async => _snapshot(parentId, title, transcript, reference, tuning);

  @override
  Future<LocalVoiceProfile> saveStyle({
    required String parentId,
    String? sourceId,
    required VoiceProfileStyle style,
    String? customTitle,
    required VoiceProfileTuning tuning,
  }) async {
    final source = profiles.singleWhere((p) => p.id == (sourceId ?? parentId));
    return _snapshot(
      parentId,
      customTitle ?? style.label,
      source.transcript,
      references[source.id]!,
      tuning,
      style,
    );
  }

  LocalVoiceProfile _snapshot(
    String parent,
    String name,
    String transcript,
    Uint8List wav,
    VoiceProfileTuning tuning, [
    VoiceProfileStyle? style,
  ]) {
    final entry = LocalVoiceProfile(
      id: 'v-${profiles.length}',
      name: name,
      transcript: transcript,
      tuning: tuning,
      version: VoiceProfileVersionInfo(
        parentId: parent,
        savedAt: DateTime.utc(2026),
        style: style,
      ),
    );
    profiles.add(entry);
    references[entry.id] = Uint8List.fromList(wav);
    return entry;
  }
}

class _AuditionStudio extends _Studio implements VoiceProfileAuditionPlayback {
  bool completePlayback = false;
  int requests = 0;

  @override
  Future<bool> playToCompletion(
    Uint8List wav, {
    double attenuationDb = 0,
  }) async {
    requests++;
    if (!completePlayback) return false;
    await play(wav, attenuationDb: attenuationDb);
    return true;
  }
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
              widget.key == const ValueKey('voice-profiles-library') ||
              widget.key == const ValueKey('guided-voice-recording')),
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

Uint8List _guidedWav(int count, int Function(int) sample) {
  final pcm = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    pcm.setInt16(i * 2, sample(i), Endian.little);
  }
  return voiceWav(pcm: pcm.buffer.asUint8List());
}

Future<void> _finishGuided(WidgetTester tester, String take) async {
  final record = find.widgetWithText(
    HermesSecondaryButton,
    'Record take $take',
  );
  await _reveal(tester, record);
  expect(tester.widget<HermesSecondaryButton>(record).onTap, isNotNull);
  await _tap(tester, 'Record take $take');
  await _tap(tester, 'Stop recording', settle: false);
  // In a short viewport, keep this slot mounted while its status changes.
  await _reveal(tester, find.text('Take $take'));
  // The real local quality worker runs outside the widget test's fake clock.
  await tester.runAsync(() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (find.text('Checking recording…').evaluate().isNotEmpty &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump();
    }
  });
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('can restore an unconfirmed first shared choice in My Voices', (
    tester,
  ) async {
    final prior = SharedPreferencesStorePlatform.instance;
    SharedPreferences.resetStatic();
    final storage = _SharedChoiceStorage();
    SharedPreferencesStorePlatform.instance = storage;
    addTearDown(() {
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = prior;
    });
    final prefs = await SharedPreferences.getInstance();
    final shared = LocalVoiceProfileSelection(prefs);
    final voice = VoiceService(prefs, SecureStorage());
    addTearDown(voice.dispose);
    final studio = _Studio()
      ..onUse = shared.select
      ..onRestore = shared.restore;
    final profile = await studio.createProfile(
      name: 'Original fixture',
      transcript: 'Synthetic words',
      reference: studio.original,
      tuning: const VoiceProfileTuning(),
    );
    storage.fail = true;
    await expectLater(studio.useProfile(profile.id), throwsStateError);
    expect(studio.activeProfileId, isNull);
    expect((await storage.getAll())[_SharedChoiceStorage.key], profile.id);
    await _open(tester, studio, replyVoice: voice);

    await _tap(tester, 'Use previous voice');
    expect(
      (await storage.getAll()).containsKey(_SharedChoiceStorage.key),
      isFalse,
    );
    expect(
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud),
      isNull,
    );
    expect(find.text('Use previous voice'), findsNothing);
  });

  for (final withHistory in [false, true]) {
    testWidgets(
      'retry keeps an inherited shared choice (history: $withHistory)',
      (tester) async {
        final prior = SharedPreferencesStorePlatform.instance;
        SharedPreferences.resetStatic();
        final storage = _SharedChoiceStorage();
        SharedPreferencesStorePlatform.instance = storage;
        addTearDown(() {
          SharedPreferences.resetStatic();
          SharedPreferencesStorePlatform.instance = prior;
        });
        final prefs = await SharedPreferences.getInstance();
        final shared = LocalVoiceProfileSelection(prefs);
        final voice = VoiceService(prefs, SecureStorage());
        addTearDown(voice.dispose);
        final studio = _VersionStudio()..onUse = shared.select;
        final original = await studio.createProfile(
          name: 'Original fixture',
          transcript: 'Synthetic words',
          reference: studio.original,
          tuning: const VoiceProfileTuning(),
        );
        final replacement = withHistory
            ? await studio.saveReferenceVersion(
                parentId: original.id,
                title: 'Version fixture',
                transcript: original.transcript,
                reference: studio.original,
                tuning: original.tuning,
              )
            : await studio.createProfile(
                name: 'Another fixture',
                transcript: original.transcript,
                reference: studio.original,
                tuning: original.tuning,
              );
        await studio.useProfile(original.id);
        storage.fail = true;
        await expectLater(studio.useProfile(replacement.id), throwsStateError);
        expect(
          (await storage.getAll())[_SharedChoiceStorage.key],
          replacement.id,
        );
        await _open(tester, studio, replyVoice: voice);

        final replacementCard = find.byKey(
          ValueKey(
            withHistory ? 'voice-history-${replacement.id}' : replacement.id,
          ),
        );
        final remove = find.descendant(
          of: replacementCard,
          matching: withHistory
              ? find.widgetWithText(TextButton, 'Remove')
              : find.widgetWithText(HermesSecondaryButton, 'Delete profile'),
        );
        await _reveal(tester, replacementCard);
        if (withHistory) {
          expect(remove, findsNothing);
        } else {
          expect(remove, findsOneWidget);
          expect(tester.widget<HermesSecondaryButton>(remove).onTap, isNull);
        }

        await _tap(tester, 'Retry voice selection');
        expect(storage.sharedWrites, [
          original.id,
          replacement.id,
          original.id,
        ]);
        expect((await storage.getAll())[_SharedChoiceStorage.key], original.id);
        expect(
          voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud),
          isNull,
        );
        await _reveal(tester, replacementCard);
        if (withHistory) {
          expect(tester.widget<TextButton>(remove).onPressed, isNotNull);
        } else {
          expect(tester.widget<HermesSecondaryButton>(remove).onTap, isNotNull);
        }
      },
    );
  }

  testWidgets(
    'saving a style keeps the original in use until explicit selection',
    (tester) async {
      final studio = _VersionStudio();
      final original = await studio.createProfile(
        name: 'Original voice',
        transcript: 'First recording',
        reference: _guidedWav(48000, (i) => i.isEven ? 2200 : -2200),
        tuning: const VoiceProfileTuning(),
      );
      studio.activeProfileId = original.id;
      await _open(tester, studio);
      await _tap(tester, 'Create a version or style');
      await _tap(tester, 'Narrator');
      final name = find.byKey(const ValueKey('voice-profile-name'));
      await _reveal(tester, name);
      expect(tester.widget<TextField>(name).controller!.text, 'Narrator');
      expect(tester.widget<TextField>(name).readOnly, isTrue);
      expect(
        find.text('Choose Custom to use a different name.'),
        findsOneWidget,
      );
      await _tap(tester, 'Custom');
      await _reveal(tester, name);
      expect(tester.widget<TextField>(name).readOnly, isFalse);
      await _tap(tester, 'Narrator');
      expect(await _primaryEnabled(tester, 'Save as new version'), isFalse);
      await _tap(tester, 'Compare voices');
      await _tap(tester, 'Save as new version');
      final style = (await studio.listVersions(original.id)).single;
      expect(style.version!.style, VoiceProfileStyle.narrator);
      expect(style.tuning.pace, 0.94);
      expect(studio.references[style.id], studio.references[original.id]);
      expect(studio.activeProfileId, original.id);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await _tap(tester, 'Use this version');
      expect(studio.activeProfileId, style.id);
      await _tap(tester, 'Use original');
      expect(studio.activeProfileId, original.id);
    },
  );

  testWidgets('starter voice opens as an unsaved on-device draft', (
    tester,
  ) async {
    final studio = _Studio()..activeProfileId = 'previous';
    await _open(tester, studio);
    await _tap(tester, 'Create without recording');
    final use = find.text('Continue');
    await tester.ensureVisible(use);
    _resume(tester);
    await tester.runAsync(() async {
      await tester.tap(use);
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pumpAndSettle();
    final name = tester.widget<TextField>(
      find.byKey(const ValueKey('voice-profile-name')),
    );
    expect(name.controller!.text, 'Field Notes · Balanced');
    await _tap(tester, 'Compare voices');
    expect(studio.comparisonCalls.single.transcript, contains('workbench'));
    expect(studio.profiles, isEmpty);
    expect(studio.activeProfileId, 'previous');
    expect(studio.starts, 0);
  });

  testWidgets('recorded draft opens reference editor and audition bench', (
    tester,
  ) async {
    final studio = _AuditionStudio()
      ..recordedWav = _guidedWav(48000, (i) => i.isEven ? 2500 : -2500);
    _resume(tester);
    await _open(tester, studio);
    await _tap(tester, 'New profile');
    await _tap(tester, 'Record my voice');
    await _tap(tester, 'Stop recording');
    await _enter(tester, 'voice-profile-name', 'Synthetic draft');
    await _tap(tester, 'Edit recording');
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
    for (final completed in [false, true]) {
      studio.completePlayback = completed;
      await _tap(tester, 'Audition bench');
      await _tap(tester, 'Generate sample');
      await _tap(tester, 'Play saved'); // The only sample is this new draft.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(await _primaryEnabled(tester, 'Save preset'), completed);
    }
    expect(studio.requests, 2);
    expect(studio.played, hasLength(1));
    expect(studio.profiles, isEmpty);
  });

  for (final cover in [false, true]) {
    testWidgets('My Voices edited recording return (reentrant cover: $cover)', (
      tester,
    ) async {
      final wav = _guidedWav(48000, (i) => i.isEven ? 2500 : -2500);
      final studio = _Studio()..recordedWav = wav;
      await _open(tester, studio);
      await _tap(tester, 'New profile');
      await _tap(tester, 'Record my voice');
      await _tap(tester, 'Stop recording');
      await _enter(
        tester,
        'voice-profile-transcript',
        'Keep these spoken words.',
      );
      await _tap(tester, 'Edit recording');
      final slider = find.byKey(const ValueKey('voice-reference-trim-start'));
      tester.widget<Slider>(slider).onChanged!(4000);
      await tester.pump();
      final use = find.widgetWithText(FilledButton, 'Use edited recording');
      await tester.scrollUntilVisible(use, 120);
      final context = tester.element(use);
      final navigator = Navigator.of(context);
      final child = ModalRoute.of(context)!;
      // Invoke the real button and change the route stack without yielding to
      // the pending result. The parent is already current again on delivery.
      tester.widget<FilledButton>(use).onPressed!();
      expect(child.isCurrent, isFalse);
      if (cover) {
        final covering = MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Temporary cover')),
        );
        unawaited(navigator.push(covering));
        expect(covering.isCurrent, isTrue);
        navigator.pop();
        expect(covering.isCurrent, isFalse);
      }
      await tester.pumpAndSettle();
      await _tap(tester, 'Compare voices');
      final call = studio.comparisonCalls.single;
      expect(call.transcript, cover ? 'Keep these spoken words.' : '');
      expect(
        call.reference,
        cover ? wav : _guidedWav(44000, (i) => i.isEven ? 2500 : -2500),
      );
      expect(studio.profiles, isEmpty);
    });
  }

  testWidgets('guided recording flags clipping, low level and long silence', (
    tester,
  ) async {
    final studio = _Studio()
      ..recordedWav = _guidedWav(24000 * 3, (i) {
        if (i < 8) return 32767;
        if (i < 36000) return 0;
        return (125 * math.sin(i * 2 * math.pi / 120)).round();
      });
    await _open(tester, studio);
    await _tap(tester, 'Guided recording');
    expect(studio.starts, 0);
    await _finishGuided(tester, 'A');
    await _reveal(tester, find.textContaining('Clipping detected'));
    await _reveal(tester, find.textContaining('Low or little speech'));
    await _reveal(tester, find.textContaining('Long quiet span'));
    expect(studio.profiles, isEmpty);
    expect(studio.activeProfileId, isNull);
  });

  testWidgets(
    'guided A/B serializes neutral unseen previews and saves the chosen original without activation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final studio = _Studio()..activeProfileId = 'previous';
      final first = _guidedWav(
        24000,
        (i) => (5700 * math.sin(i * 2 * math.pi / 120)).round(),
      );
      final second = _guidedWav(
        26400,
        (i) => (6500 * math.sin(i * 2 * math.pi / 110)).round(),
      );
      final gate = Completer<VoiceProfileComparison>();
      studio.comparisonForReference = (_) => studio.result();
      await _open(tester, studio, textScale: 1.7);
      await _tap(tester, 'Guided recording');
      studio.recordedWav = first;
      await _finishGuided(tester, 'A');
      studio.recordedWav = second;
      await _finishGuided(tester, 'B');
      await _tap(tester, 'Both takes read the full script');
      studio.compareGate = gate;
      await _tap(tester, 'Generate A/B previews', settle: false);
      expect(studio.comparisonCalls, hasLength(1));
      expect(studio.played, isEmpty);
      expect(studio.profiles, isEmpty);
      studio.compareGate = null;
      final a = studio._preview(studio.tuned, -12, .2);
      gate.complete(
        VoiceProfileComparison(
          original: studio.result().original,
          clone: a,
          tuned: a,
          sameWords: false,
        ),
      );
      await tester.pumpAndSettle();

      expect(studio.comparisons, List.filled(2, const VoiceProfileTuning()));
      final (callA, callB) = (
        studio.comparisonCalls[0],
        studio.comparisonCalls[1],
      );
      expect(callA.text, callB.text);
      expect(callA.text, isNot(callA.transcript));
      expect(callA.transcript, callB.transcript);
      expect(callA.reference, orderedEquals(first));
      expect(callB.reference, orderedEquals(second));
      await _enter(tester, 'guided-voice-profile-name', 'Picked take');
      expect(await _primaryEnabled(tester, 'Save chosen take'), isFalse);
      final chooseB = find.widgetWithText(
        HermesSecondaryButton,
        'Choose take B',
      );
      await _reveal(tester, chooseB);
      expect(tester.widget<HermesSecondaryButton>(chooseB).onTap, isNull);
      await _tap(tester, 'Play preview A');
      await _tap(tester, 'Play preview B');
      expect(studio.played, [same(studio.tuned), same(studio.clone)]);
      expect(studio.attenuation, [0, -8]);
      await _tap(tester, 'Choose take B');
      expect(studio.profiles, isEmpty);
      expect(studio.activeProfileId, 'previous');
      await _tap(tester, 'Save chosen take');
      final profile = studio.profiles.single;
      expect(profile.name, 'Picked take');
      expect(profile.transcript, callB.transcript);
      expect(profile.tuning, const VoiceProfileTuning());
      expect(studio.references[profile.id], orderedEquals(second));
      expect(studio.activeProfileId, 'previous');
      await _reveal(tester, find.text('Picked take'));
      expect(find.text('Play preview B'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('guided cancel drops a late A preview without starting B', (
    tester,
  ) async {
    final studio = _Studio()
      ..activeProfileId = 'previous'
      ..recordedWav = _guidedWav(24000, (i) => i.isEven ? 2000 : -2000);
    await _open(tester, studio);
    await _tap(tester, 'Guided recording');
    await _finishGuided(tester, 'A');
    await _finishGuided(tester, 'B');
    await _tap(tester, 'Both takes read the full script');
    final gate = studio.compareGate = Completer<VoiceProfileComparison>();
    await _tap(tester, 'Generate A/B previews', settle: false);
    expect(studio.comparisonCalls, hasLength(1));
    final stops = studio.stops;
    await _tap(tester, 'Cancel');
    expect(studio.stops, greaterThan(stops));
    gate.complete(studio.result());
    await tester.pumpAndSettle();
    expect(studio.comparisonCalls, hasLength(1));
    expect(find.text('Play preview A'), findsNothing);
    await _reveal(tester, find.text('Generate A/B previews'));
    expect(studio.played, isEmpty);
    expect(studio.profiles, isEmpty);
    expect(studio.activeProfileId, 'previous');
  });

  testWidgets('guided Back cancels a pending microphone start', (tester) async {
    final studio = _Studio()..startGate = Completer<void>();
    await _open(tester, studio);
    await _tap(tester, 'Guided recording');
    await _tap(tester, 'Record take A', settle: false);
    expect(studio.starts, 1);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(studio.cancels, 1);
    studio.startGate!.complete();
    await tester.pumpAndSettle();
    await _tap(tester, 'Guided recording');
    await _reveal(tester, find.text('Record take A'));
    expect(studio.profiles, isEmpty);
  });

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

  testWidgets(
    'manual override reset names the shared voice, not the previous voice',
    (tester) async {
      const sharedId = '11111111111111111111111111111111';
      const manualId = '22222222222222222222222222222222';
      SharedPreferences.setMockInitialValues({
        'voice_saved_profile_manual_read_aloud_v1': manualId,
        'voice_local_profile_auto_read': true,
      });
      final voice = VoiceService(
        await SharedPreferences.getInstance(),
        SecureStorage(),
      );
      addTearDown(voice.dispose);
      final studio = _Studio()
        ..activeProfileId = sharedId
        ..profiles.addAll(const [
          LocalVoiceProfile(
            id: sharedId,
            name: 'Shared clone',
            transcript: '',
            tuning: VoiceProfileTuning(),
          ),
          LocalVoiceProfile(
            id: manualId,
            name: 'Manual clone',
            transcript: '',
            tuning: VoiceProfileTuning(),
          ),
        ]);
      await _open(tester, studio, replyVoice: voice);
      await _tap(tester, 'Restore shared Read Aloud voice');
      expect(
        voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud),
        isNull,
      );
      expect(studio.activeProfileId, sharedId);
      expect(voice.useLocalProfileForAutoRead, isTrue);
      await _tap(tester, 'Use previous voice');
      expect(studio.activeProfileId, isNull);
      expect(voice.useLocalProfileForAutoRead, isTrue);
    },
  );

  testWidgets('per-mode default is acknowledged without opting in', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final voice = VoiceService(prefs, SecureStorage());
    addTearDown(voice.dispose);
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('voice-mode-ui-'),
    ))!;
    addTearDown(() => root.delete(recursive: true));
    const channel = MethodChannel('hermes/local_voice_clone');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final store = LocalVoiceProfileStore(rootProvider: () async => root);
    final profile = (await tester.runAsync(
      () => store.createProfile(
        name: 'Calm Take',
        transcript: 'Matching words',
        reference: voiceWav(pcm: List.filled(48000, 1)),
        tuning: const VoiceProfileTuning(),
      ),
    ))!;
    final studio = _Studio()..profiles.add(profile);
    await _open(tester, studio, replyVoice: voice);
    await _tap(tester, 'Auto Read voice');
    final calm = find.descendant(
      of: find.byKey(const ValueKey('voice-mode-options')),
      matching: find.text(profile.name),
    );
    expect(calm.hitTestable(), findsOneWidget);
    await tester.tap(calm.hitTestable());
    await tester.pumpAndSettle();
    // The store reads an actual WAV; allow both the real I/O and pending
    // fake-zone platform acknowledgements to drain, not just animation frames.
    for (
      var i = 0;
      i < 60 &&
          voice.defaultPlaybackProfileId(PlaybackProfileRoute.autoRead) !=
              profile.id;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.autoRead),
      profile.id,
    );
    expect(
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud),
      isNull,
    );
    expect(
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.liveVoice),
      isNull,
    );
    expect(voice.useLocalProfileForAutoRead, isFalse);
    expect(studio.activeProfileId, isNull);
    await _tap(tester, 'Use profile for Auto Read');
    expect(voice.useLocalProfileForAutoRead, isTrue);
    expect(voice.useLocalProfileForLiveVoice, isFalse);
  });

  testWidgets('My Voices opens global and exact-profile pronunciation scopes', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final voice = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    addTearDown(voice.dispose);
    final studio = _Studio()
      ..profiles.add(
        const LocalVoiceProfile(
          id: 'saved-profile',
          name: 'Calm voice',
          transcript: 'Reference',
          tuning: VoiceProfileTuning(),
        ),
      );
    await _open(tester, studio, replyVoice: voice);
    await _tap(tester, 'Say it like this');
    final editor = find.byType(VoicePronunciationEditor);
    expect(tester.widget<VoicePronunciationEditor>(editor).profileId, isNull);
    expect(
      tester.widget<VoicePronunciationEditor>(editor).store,
      same(voice.voicePronunciationStore),
    );
    expect(
      tester.widget<VoicePronunciationEditor>(editor).playPreview,
      isNotNull,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    await _tap(tester, 'Profile pronunciation');
    expect(
      tester.widget<VoicePronunciationEditor>(editor).profileId,
      'saved-profile',
    );
    expect(
      tester.widget<VoicePronunciationEditor>(editor).profileName,
      'Calm voice',
    );
    expect(studio.activeProfileId, isNull);
    expect(
      voice.defaultPlaybackProfileId(PlaybackProfileRoute.manualReadAloud),
      isNull,
    );
  });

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
      expect(find.text('Try closer timing and pitch'), findsNothing);
      await _tap(tester, 'Use the original words');
      await _tap(tester, 'Compare voices');
      await _tap(tester, 'Try closer timing and pitch');
      final pace = find.byKey(const ValueKey('voice-profile-pace'));
      await _reveal(tester, pace);
      expect(tester.widget<Slider>(pace).value, closeTo(0.92, 0.001));
      expect(studio.profiles, isEmpty);
      expect(studio.activeProfileId, isNull);
      expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
      final pauses = find.byKey(const ValueKey('voice-profile-pause'));
      await _reveal(tester, pauses);
      expect(tester.widget<Slider>(pauses).value, 1.25);
      expect(await _primaryEnabled(tester, 'Save preset'), isFalse);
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

  testWidgets('tone selection stays on the draft and survives timing edits', (
    tester,
  ) async {
    final studio = _Studio();
    await _open(tester, studio);
    await _tap(tester, 'New profile');
    await _enter(tester, 'voice-profile-name', 'Warm voice');
    await _tap(tester, 'Import Clone My Voice reference');
    await _enter(tester, 'voice-profile-transcript', 'Use a matching line');
    await _tap(tester, 'Use the original words');
    await _tap(tester, 'Tone');
    await _tap(tester, 'Warm');
    final pace = find.byKey(const ValueKey('voice-profile-pace'));
    await _reveal(tester, pace);
    tester.widget<Slider>(pace).onChanged!(1.05);
    await tester.pumpAndSettle();
    await _tap(tester, 'Compare voices');
    expect(studio.comparisons.last.sound, VoiceProfileSound.warm);
    await _tap(tester, 'Try closer timing and pitch');
    expect(studio.profiles, isEmpty);
    expect(studio.activeProfileId, isNull);
    await _tap(tester, 'Compare voices');
    expect(studio.comparisons.last.sound, VoiceProfileSound.warm);
    await _tap(tester, 'Save preset');
    expect(studio.profiles.single.tuning.sound, VoiceProfileSound.warm);
    expect(studio.activeProfileId, isNull);
  });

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
      expect(
        studio.comparisonCalls.last.transcript,
        studio.comparisonCalls.last.text,
      );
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
