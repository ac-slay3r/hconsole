import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/local_voice_clone_screen.dart';
import 'package:hermes_android/core/screens/local_voice_profiles_screen.dart';
import 'package:hermes_android/core/screens/voice_settings_screen.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/local_voice_clone_controller.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/hermes_ui.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'voice/local_voice_clone_wav_fixture.dart';

Widget _host(Widget home) => MaterialApp(
  localizationsDelegates: Strings.localizationsDelegates,
  supportedLocales: Strings.supportedLocales,
  theme: AppTheme.fromId('dark'),
  home: home,
);

class _Fixture {
  _Fixture({this.installed = true, this.saved = false});

  bool installed;
  bool saved;
  final download = Completer<void>();
  Completer<void>? previewGate;
  late void Function(double) showProgress;
  final previews = <String>[];
  int installs = 0;
  int starts = 0;
  int finishes = 0;
  int saves = 0;
  int removals = 0;
  int stops = 0;

  late final controller = LocalVoiceCloneController(
    checkModel: () async => installed,
    downloadModel: (progress) async {
      installs++;
      showProgress = progress;
      if (installs == 1) await download.future;
      installed = true;
    },
    checkSavedVoice: () async => saved,
    saveVoice: (wav) async {
      saves++;
      saved = true;
    },
    deleteVoice: () async {
      removals++;
      saved = false;
    },
    record: () async => starts++,
    finishRecording: () async {
      finishes++;
      return Uint8List.fromList([1]);
    },

    playPreview: (wav, text) async {
      previews.add(text);
      await previewGate?.future;
    },
    cancelPreview: () async => stops++,
    closeRecorder: () async {},
  );
}

Future<void> _pushSetup(
  WidgetTester tester,
  _Fixture fixture, {
  Future<Uint8List?> Function()? pickWav,
}) async {
  await tester.pumpWidget(
    _host(
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => LocalVoiceCloneScreen(
                  controller: fixture.controller,
                  pickWav: pickWav,
                ),
              ),
            ),
            child: const Text('Open setup'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open setup'));
  await tester.pumpAndSettle();
}

Future<void> _scrollTo(WidgetTester tester, String label) async {
  final finder = find.text(label);
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(finder, 100);
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  expect(finder.hitTestable(), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, String label) async {
  await _scrollTo(tester, label);
  await tester.tap(find.text(label).hitTestable());
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('default WAV import uses the private bytes channel only', (
    tester,
  ) async {
    const picker = MethodChannel('hermes/local_voice_clone_picker');
    const legacyPicker = MethodChannel(
      'miguelruivo.flutter.plugins.filepicker',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    final legacyCalls = <MethodCall>[];
    final selection = Completer<Uint8List>();
    messenger.setMockMethodCallHandler(picker, (call) async {
      calls.add(call.method);
      expect(call.arguments, isNull);
      return selection.future;
    });
    messenger.setMockMethodCallHandler(legacyPicker, (call) async {
      legacyCalls.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(picker, null);
      messenger.setMockMethodCallHandler(legacyPicker, null);
    });

    final fixture = _Fixture();
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Import WAV');
    expect(calls, ['pickWavBytes']);
    expect(legacyCalls, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    selection.complete(voiceWav());
    await tester.pumpAndSettle();
    expect(fixture.controller.hasDraft, isTrue);
    expect(fixture.saves, 0);
  });

  testWidgets('Voice settings opens one My Voices destination directly', (
    tester,
  ) async {
    tester.binding.platformDispatcher.localesTestValue = [const Locale('es')];
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final voice = VoiceService(
      await SharedPreferences.getInstance(),
      SecureStorage(),
    );
    try {
      await tester.pumpWidget(_host(VoiceSettingsScreen(voiceService: voice)));
      await tester.pumpAndSettle();
      expect(
        Localizations.localeOf(
          tester.element(find.byType(VoiceSettingsScreen)),
        ).languageCode,
        'es',
      );
      await _scrollTo(tester, 'My Voices');
      await tester.tap(find.text('My Voices').hitTestable());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(LocalVoiceProfilesScreen), findsOneWidget);
      expect(find.text('My Voices'), findsOneWidget);
      expect(find.text('Voice Profiles').hitTestable(), findsNothing);
      expect(find.text('Clone My Voice').hitTestable(), findsNothing);
      final auto = find.byKey(const ValueKey('my-voices-auto-read'));
      final live = find.byKey(const ValueKey('my-voices-live-voice'));
      expect(tester.widget<SwitchListTile>(auto).value, isFalse);
      expect(tester.widget<SwitchListTile>(live).value, isFalse);
      expect(tester.widget<SwitchListTile>(auto).onChanged, isNull);
      expect(tester.widget<SwitchListTile>(live).onChanged, isNull);
    } finally {
      // Dispose the lazily created controller inside the widget test's zone.
      await tester.pumpWidget(const SizedBox.shrink());
      await voice.dispose();
    }
  });

  testWidgets('model download shows progress and retries without recording', (
    tester,
  ) async {
    final fixture = _Fixture(installed: false);
    await _pushSetup(tester, fixture);
    expect(fixture.installs, 0);
    expect(find.textContaining('About 98 MB'), findsOneWidget);
    expect(find.text('Record my voice'), findsNothing);

    await tester.tap(find.text('Download model').hitTestable());
    await tester.pump();
    final progress = find.byType(LinearProgressIndicator);
    expect(tester.widget<LinearProgressIndicator>(progress).value, 0.0);
    fixture.showProgress(.42);
    await tester.pump();
    expect(find.text('42%'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(progress).value, .42);

    fixture.download.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Model download failed'), findsOneWidget);
    await _tap(tester, 'Retry download');

    expect(find.text('Model ready', findRichText: true), findsOneWidget);
    expect(find.text('Record my voice'), findsOneWidget);
    expect(fixture.installs, 2);
    expect(fixture.starts, 0);
  });

  testWidgets('compact setup saves only after a completed fixed preview', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 475));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = _Fixture()..previewGate = Completer<void>();
    await _pushSetup(tester, fixture);

    expect(fixture.starts, 0);
    await _tap(tester, 'Record my voice');
    expect(fixture.starts, 1);
    await _tap(tester, 'Stop recording');
    await _scrollTo(tester, 'Use for Read Aloud');
    final useButton = find.ancestor(
      of: find.text('Use for Read Aloud'),
      matching: find.byType(HermesPrimaryButton),
    );
    expect(tester.widget<HermesPrimaryButton>(useButton).onTap, isNull);

    await _tap(tester, 'Preview voice');
    expect(fixture.previews, [
      'The first light warmed the windows as the city woke up.',
    ]);
    expect(tester.widget<HermesPrimaryButton>(useButton).onTap, isNull);
    expect(fixture.saves, 0);
    fixture.previewGate!.complete();
    await tester.pumpAndSettle();
    expect(fixture.saves, 0);
    await _tap(tester, 'Use for Read Aloud');
    expect(fixture.saves, 1);
    expect(fixture.controller.hasSavedVoice, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('uses the WAV parser for bytes returned by the picker', (
    tester,
  ) async {
    final fixture = _Fixture();
    Uint8List? picked;
    await _pushSetup(tester, fixture, pickWav: () async => picked);
    await _tap(tester, 'Import WAV');
    expect(find.text('Choose a readable PCM WAV file.'), findsNothing);
    expect(fixture.controller.hasDraft, isFalse);
    picked = Uint8List.fromList([1, 2, 3]);
    await _tap(tester, 'Import WAV');
    expect(find.textContaining('Could not use this WAV'), findsOneWidget);
    expect(fixture.controller.hasDraft, isFalse);
    picked = voiceWav(withMetadata: true);
    await _tap(tester, 'Import WAV');
    expect(fixture.controller.hasDraft, isTrue);
    expect(fixture.saves, 0);
  });

  testWidgets('picker errors do not reveal document names or paths', (
    tester,
  ) async {
    final fixture = _Fixture();
    await _pushSetup(
      tester,
      fixture,
      pickWav: () async => throw PlatformException(
        code: 'read_failed',
        message: '/private/sensitive-name.wav',
      ),
    );
    await _tap(tester, 'Import WAV');
    expect(find.text('Choose a readable PCM WAV file.'), findsOneWidget);
    expect(find.textContaining('sensitive-name.wav'), findsNothing);
    expect(fixture.controller.hasDraft, isFalse);
  });

  testWidgets('Back cannot import a stale file picker result', (tester) async {
    final fixture = _Fixture();
    final picker = Completer<Uint8List?>();
    await _pushSetup(tester, fixture, pickWav: () => picker.future);
    await _tap(tester, 'Import WAV');
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(
      find.byType(LocalVoiceCloneScreen, skipOffstage: false),
      findsOneWidget,
    );
    picker.complete(voiceWav());
    await tester.pumpAndSettle();
    expect(find.text('Open setup'), findsOneWidget);
    expect(fixture.controller.hasDraft, isFalse);
    expect(fixture.stops, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('returning to an active download preserves its retry action', (
    tester,
  ) async {
    final fixture = _Fixture(installed: false);
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Download model');
    fixture.showProgress(.28);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Open setup');
    expect(find.text('28%'), findsOneWidget);
    fixture.download.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Retry download').hitTestable(), findsOneWidget);
  });

  testWidgets('Back keeps or discards the current recording explicitly', (
    tester,
  ) async {
    final fixture = _Fixture();
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Record my voice');
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Discard this recording?'), findsOneWidget);
    await _tap(tester, 'Keep editing');
    expect(fixture.controller.isRecording, isTrue);
    expect(fixture.finishes, 0);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Discard');
    expect(find.text('Open setup'), findsOneWidget);
    expect(fixture.finishes, 1);
    expect(fixture.controller.isRecording, isFalse);
    expect(fixture.controller.hasDraft, isFalse);
  });

  testWidgets('backgrounding discards pending recording state', (tester) async {
    final fixture = _Fixture();
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Record my voice');
    expect(fixture.controller.isRecording, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    expect(fixture.controller.isRecording, isFalse);
    expect(fixture.controller.hasDraft, isFalse);
    expect(find.text('Record my voice').hitTestable(), findsOneWidget);
  });

  testWidgets('discard during preview disregards its late completion', (
    tester,
  ) async {
    final fixture = _Fixture(saved: true)..previewGate = Completer<void>();
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Record my voice');
    await _tap(tester, 'Stop recording');
    await _tap(tester, 'Preview voice');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await _tap(tester, 'Discard');
    expect(find.text('Open setup'), findsOneWidget);
    fixture.previewGate!.complete();
    await tester.pumpAndSettle();
    expect(fixture.saves, 0);
    expect(fixture.controller.hasDraft, isFalse);
    expect(fixture.controller.hasSavedVoice, isTrue);
    expect(fixture.controller.previewed, isFalse);
    expect(fixture.stops, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('removing the saved voice requires confirmation', (tester) async {
    final fixture = _Fixture(saved: true);
    await _pushSetup(tester, fixture);
    await _tap(tester, 'Remove voice');
    expect(find.textContaining('restore your default'), findsOneWidget);
    await _tap(tester, 'Keep voice');
    expect(fixture.removals, 0);
    await _tap(tester, 'Remove voice');
    await _tap(tester, 'Remove and restore');
    expect(fixture.removals, 1);
    expect(fixture.controller.hasSavedVoice, isFalse);
  });
}
