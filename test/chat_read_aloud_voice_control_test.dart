import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/local_voice_profiles_screen.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/chat/chat_read_aloud_voice_control.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

const _voice = ValueKey('chat-read-aloud-voice-button');
const _options = ValueKey('chat-read-aloud-voice-options');

class _Studio implements VoiceProfileStudio {
  _Studio(this.profiles, {this.activeProfileId});

  final List<LocalVoiceProfile> profiles;
  final writes = <String?>[];
  Completer<void>? acknowledgement;
  Completer<List<LocalVoiceProfile>>? library;
  int reads = 0;

  @override
  String? activeProfileId;

  @override
  Future<bool> modelInstalled() async => true;

  @override
  Future<List<LocalVoiceProfile>> listProfiles() async {
    reads++;
    return library?.future ?? profiles;
  }

  @override
  Future<void> useProfile(String id) => _acknowledge(id);

  @override
  Future<void> usePreviousVoice() => _acknowledge(null);

  Future<void> _acknowledge(String? id) async {
    writes.add(id);
    await acknowledgement?.future;
    activeProfileId = id;
  }

  // Any attempted capture, playback, or write outside the selection fails.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

LocalVoiceProfile _profile(int index) => LocalVoiceProfile(
  id: 'id-$index',
  name: 'Studio $index',
  transcript: 'Synthetic transcript not for the picker.',
  tuning: const VoiceProfileTuning(),
);

Future<void> _mount(
  WidgetTester tester,
  _Studio studio, {
  bool legacy = false,
  int launchers = 1,
  ValueNotifier<bool>? showControls,
  ChatReadAloudVoiceSelection? selectProfile,
}) async {
  final preferences = ChatReadAloudVoicePreferences(
    studio: studio,
    usesPreviousLocalVoice: () => legacy,
    selectProfile: selectProfile,
  );
  addTearDown(preferences.dispose);
  unawaited(preferences.refresh());
  final buttons = Column(
    children: [
      for (var i = 0; i < launchers; i++)
        ChatReadAloudVoiceControl(
          key: ValueKey(i),
          preferences: preferences,
          buildVoiceLibrary: (_) => LocalVoiceProfilesScreen(studio: studio),
          onCoveringPageChanged: (_) {},
        ),
    ],
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.fromId('dark'),
      locale: const Locale('en'),
      localizationsDelegates: Strings.localizationsDelegates,
      supportedLocales: Strings.supportedLocales,
      home: Scaffold(
        body: showControls == null
            ? buttons
            : ValueListenableBuilder<bool>(
                valueListenable: showControls,
                child: buttons,
                builder: (_, visible, child) =>
                    visible ? child! : const SizedBox.shrink(),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byKey(_voice).first.hitTestable());
  await tester.pumpAndSettle();
  expect(find.byKey(_options).hitTestable(), findsOneWidget);
  expect(_inPicker('Switch voice').hitTestable(), findsOneWidget);
}

Finder _inPicker(String text) =>
    find.descendant(of: find.byKey(_options), matching: find.text(text));

void main() {
  testWidgets('a deferred selection checks Chat ownership before writing', (
    tester,
  ) async {
    final studio = _Studio([_profile(1)]);
    final validateProfile = Completer<void>();
    var entered = false;
    await _mount(
      tester,
      studio,
      selectProfile: (id, {required isCurrent}) async {
        expect(isCurrent(), isTrue);
        entered = true;
        await validateProfile.future;
        if (!isCurrent()) return false;
        await studio.useProfile(id!);
        return true;
      },
    );
    await _open(tester);
    await tester.tap(_inPicker('Studio 1').hitTestable());
    await tester.pumpAndSettle();
    expect(entered, isTrue);
    final navigator = Navigator.of(tester.element(find.byKey(_voice)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Covering page')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Covering page').hitTestable(), findsOneWidget);
    validateProfile.complete();
    await tester.pumpAndSettle();
    expect(studio.writes, isEmpty);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Standard voice'), findsOneWidget);
  });

  testWidgets(
    'a picker result cannot mutate after its reply launcher is disposed',
    (tester) async {
      final studio = _Studio([_profile(1)]);
      final showControls = ValueNotifier(true);
      addTearDown(showControls.dispose);
      await _mount(tester, studio, showControls: showControls);
      await _open(tester);
      showControls.value = false;
      await tester.pumpAndSettle();
      expect(find.byKey(_voice), findsNothing);
      await tester.tap(_inPicker('Studio 1').hitTestable());
      await tester.pumpAndSettle();
      expect(studio.writes, isEmpty);
    },
  );

  testWidgets(
    'Chat launchers share one name read and wait for acknowledged selection',
    (tester) async {
      final studio = _Studio([
        _profile(1),
        _profile(2),
      ], activeProfileId: 'id-1');
      await _mount(tester, studio, launchers: 3);
      expect(find.text('Studio 1'), findsNWidgets(3));
      expect(studio.reads, 1);
      await _open(tester);
      expect(studio.reads, 2);
      expect(find.text(_profile(2).transcript), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(studio.writes, isEmpty);

      await _open(tester);
      final ack = studio.acknowledgement = Completer<void>();
      await tester.tap(_inPicker('Studio 2').hitTestable());
      await tester.pumpAndSettle();
      expect(studio.writes, ['id-2']);
      expect(find.text('Studio 1'), findsNWidgets(3));
      expect(find.text('Studio 2'), findsNothing);
      ack.complete();
      await tester.pumpAndSettle();
      expect(find.text('Studio 2'), findsNWidgets(3));
      expect(
        studio.reads,
        3,
        reason: 'The acknowledged name is already in the picker snapshot.',
      );
    },
  );

  testWidgets('failed voice acknowledgement shows a generic warning', (
    tester,
  ) async {
    final studio = _Studio([_profile(1)]);
    await _mount(tester, studio);
    expect(studio.reads, 0);
    await _open(tester);
    final ack = studio.acknowledgement = Completer<void>();
    await tester.tap(_inPicker('Studio 1').hitTestable());
    await tester.pumpAndSettle();
    ack.completeError(StateError('/private/reference.wav'));
    await tester.pumpAndSettle();
    expect(find.text('Standard voice'), findsOneWidget);
    expect(find.text('Studio 1'), findsNothing);
    expect(find.textContaining('reference.wav'), findsNothing);
    final strings = Strings.of(tester.element(find.byKey(_voice)));
    expect(find.text(strings.localVoiceProfilesActionError), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('restoring a profile returns to the previous local route', (
    tester,
  ) async {
    final studio = _Studio([_profile(1)], activeProfileId: 'id-1');
    await _mount(tester, studio, legacy: true);
    await _open(tester);
    await tester.tap(_inPicker('Use previous voice').hitTestable());
    await tester.pumpAndSettle();
    expect(studio.writes, [null]);
    expect(find.text('Previous on-device voice'), findsOneWidget);
  });

  testWidgets(
    'Manage voices is the tappable final option with the keyboard open',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 460));
      tester.view.devicePixelRatio = 1;
      addTearDown(() async {
        await tester.binding.setSurfaceSize(null);
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewInsets();
      });
      final studio = _Studio([for (var i = 1; i <= 12; i++) _profile(i)]);
      await _mount(tester, studio);
      await _open(tester);
      final search = find.byKey(const ValueKey('hermes-option-search'));
      await tester.tap(search.hitTestable());
      tester.view.viewInsets = const FakeViewPadding(bottom: 185);
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      final list = find
          .descendant(
            of: find.byKey(_options),
            matching: find.byType(Scrollable),
          )
          .last;
      final manage = _inPicker('Manage voices');
      expect(manage.hitTestable(), findsNothing);
      await tester.scrollUntilVisible(manage, 130, scrollable: list);
      await tester.pumpAndSettle();
      expect(manage.hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(manage).dy, lessThan(460 - 185));
      await tester.tap(manage.hitTestable());
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      final screen = find.byType(LocalVoiceProfilesScreen);
      expect(
        tester.widget<LocalVoiceProfilesScreen>(screen).studio,
        same(studio),
      );
      expect(studio.writes, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'library failure leaves Manage voices available without exposing private paths',
    (tester) async {
      final studio = _Studio([])
        ..library = Completer<List<LocalVoiceProfile>>();
      await _mount(tester, studio);
      await _open(tester);
      studio.library!.completeError(StateError('/private/voice.profile'));
      await tester.pumpAndSettle();
      final strings = Strings.of(tester.element(find.byKey(_options)));
      expect(_inPicker(strings.localVoiceProfilesLibraryError), findsOneWidget);
      expect(_inPicker('Manage voices').hitTestable(), findsOneWidget);
      expect(find.textContaining('voice.profile'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
