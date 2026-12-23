import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_settings_screen.dart';
import 'package:hermes_android/core/services/secure_storage.dart';
import 'package:hermes_android/core/services/voice/reply_playback_speed.dart';
import 'package:hermes_android/core/services/voice/voice_service.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/hermes_bot_face.dart';
import 'package:hermes_android/core/widgets/reply_playback_speed_control.dart';
import 'package:hermes_android/core/widgets/voice_stage.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('open voice stage speed picker survives Listening to Thinking', (
    tester,
  ) async {
    final speed = ValueNotifier(ReplyPlaybackSpeed.normal);
    final phase = ValueNotifier(VoiceStageState.listening);
    addTearDown(speed.dispose);
    addTearDown(phase.dispose);
    final choices = <ReplyPlaybackSpeed>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        home: TickerMode(
          enabled: false,
          child: Scaffold(
            body: ValueListenableBuilder<VoiceStageState>(
              valueListenable: phase,
              builder: (context, state, _) => VoiceStage(
                state: state,
                statusLabel: state.name,
                faceVisual: HermesBlobatarFaceVisual.tryParse(
                  shapeWire: 'blobatar:voice-test:organic',
                  profileName: 'voice-test',
                )!,
                labels: const VoiceStageLabels(
                  finishListening: 'Finish listening',
                  pause: 'Pause',
                  resume: 'Resume',
                  stopAndTalk: 'Stop and talk',
                  cancel: 'Cancel',
                  retry: 'Retry',
                  review: 'Review',
                  close: 'Close',
                ),
                onCancel: () {},
                onStopAndTalk: () {},
                playbackSpeedControl: ReplyPlaybackSpeedControl(
                  speed: speed,
                  onChanged: (value) async {
                    choices.add(value);
                    speed.value = value;
                    return true;
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('reply-playback-speed-button'));
    final options = find.byKey(const ValueKey('reply-playback-speed-options'));
    await tester.tap(chip.hitTestable());
    await tester.pumpAndSettle();
    expect(options.hitTestable(), findsOneWidget);

    phase.value = VoiceStageState.thinking;
    await tester.pumpAndSettle();
    expect(options.hitTestable(), findsOneWidget);
    final choice = find.descendant(of: options, matching: find.text('1.5×'));
    await tester.tap(choice.hitTestable());
    await tester.pumpAndSettle();

    expect(options, findsNothing);
    expect(choices, [ReplyPlaybackSpeed.oneHalf]);
    expect(
      find.descendant(of: chip, matching: find.text('1.5×')),
      findsOneWidget,
    );
  });

  testWidgets('chooses a reply playback speed and restores it on reopen', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    Future<Finder> openSpeedRow() async {
      final voice = VoiceService(prefs, SecureStorage());
      addTearDown(voice.dispose);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          theme: AppTheme.fromId('dark'),
          home: VoiceSettingsScreen(voiceService: voice, preferences: prefs),
        ),
      );
      await tester.pumpAndSettle();
      final reading = find.byKey(const ValueKey('voice_reading_section'));
      await tester.ensureVisible(reading);
      await tester.pumpAndSettle();
      await tester.tap(reading);
      await tester.pumpAndSettle();
      final row = find.text('Playback speed');
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      return row;
    }

    final row = await openSpeedRow();
    expect(find.text('1×'), findsOneWidget);
    await tester.tap(row.hitTestable());
    await tester.pumpAndSettle();
    final options = find.byKey(const ValueKey('reply-playback-speed-options'));
    expect(options, findsOneWidget);
    for (final label in ['0.75×', '1×', '1.25×', '1.5×', '1.75×', '2×']) {
      expect(
        find.descendant(of: options, matching: find.text(label)),
        findsOneWidget,
      );
    }
    await tester.tap(find.descendant(of: options, matching: find.text('1.5×')));
    await tester.pumpAndSettle();
    expect(find.text('1.5×'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await prefs.reload();
    await openSpeedRow();
    expect(find.text('1.5×'), findsOneWidget);
  });

  testWidgets('voice stage speed menu stays usable on a short narrow screen', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 430));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final speed = ValueNotifier(ReplyPlaybackSpeed.normal);
    addTearDown(speed.dispose);
    var pauses = 0;
    final choices = <ReplyPlaybackSpeed>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.fromId('dark'),
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        locale: const Locale('en'),
        home: TickerMode(
          enabled: false,
          child: Scaffold(
            body: VoiceStage(
              state: VoiceStageState.speaking,
              statusLabel: 'Speaking',
              faceVisual: HermesBlobatarFaceVisual.tryParse(
                shapeWire: 'blobatar:voice-test:organic',
                profileName: 'voice-test',
              )!,
              labels: const VoiceStageLabels(
                finishListening: 'Finish listening',
                pause: 'Pause',
                resume: 'Resume',
                stopAndTalk: 'Stop and talk',
                cancel: 'Cancel',
                retry: 'Retry',
                review: 'Review',
                close: 'Close',
              ),
              onPause: () => pauses++,
              onCancel: () {},
              onStopAndTalk: () {},
              playbackSpeedControl: ReplyPlaybackSpeedControl(
                speed: speed,
                onChanged: (value) async {
                  choices.add(value);
                  speed.value = value;
                  return true;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final button = find.byKey(const ValueKey('reply-playback-speed-button'));
    final options = find.byKey(const ValueKey('reply-playback-speed-options'));
    expect(button.hitTestable(), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(options, findsOneWidget);
    expect(
      find.text('Applies to the next spoken reply or replay on this device.'),
      findsOneWidget,
    );
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(choices, isEmpty);

    await tester.tap(button);
    await tester.pumpAndSettle();
    final fastest = find.descendant(of: options, matching: find.text('2×'));
    await tester.ensureVisible(fastest);
    await tester.pumpAndSettle();
    await tester.tap(fastest.hitTestable());
    await tester.pumpAndSettle();
    expect(choices, [ReplyPlaybackSpeed.doubleSpeed]);
    expect(
      find.descendant(of: button, matching: find.text('2×')),
      findsOneWidget,
    );
    expect(pauses, 0);
    await tester.tap(find.byKey(const ValueKey('voice-stage-pause')));
    expect(pauses, 1);
    expect(tester.takeException(), isNull);
  });
}
