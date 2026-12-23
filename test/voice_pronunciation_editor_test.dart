import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_pronunciation_editor.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation.dart';
import 'package:hermes_android/core/services/voice/voice_pronunciation_store.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

const _profile = '11111111111111111111111111111111';

void main() {
  testWidgets('auditions unsaved speech and cancels the request on Back', (
    tester,
  ) async {
    final store = _Store();
    final playback = Completer<void>();
    VoicePronunciationPreview? request;
    await _open(
      tester,
      store,
      playPreview: (preview) {
        request = preview;
        return playback.future;
      },
    );
    await _draft(tester);
    await _enter(
      tester,
      'Preview text (optional)',
      'Acme [manual](https://example.test/Acme)',
    );
    await _tap(tester, 'Play preview');
    expect(request?.speech, 'ack mee manual.');
    expect(request?.profileId, isNull);
    expect(request?.isCurrent, isTrue);
    expect(store.writes, 0);

    var cancelled = false;
    unawaited(request!.cancelled.then((_) => cancelled = true));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(cancelled, isTrue);
    expect(request?.isCurrent, isFalse);
    playback.completeError(StateError('expired audio work'));
    await tester.pumpAndSettle();
    expect(find.text('Open editor'), findsOneWidget);
    expect(store.writes, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Stop retires the audition before the next preview starts', (
    tester,
  ) async {
    final store = _Store();
    final requests = <VoicePronunciationPreview>[];
    final playback = [Completer<void>(), Completer<void>()];
    await _open(
      tester,
      store,
      playPreview: (request) {
        requests.add(request);
        return playback[requests.length - 1].future;
      },
    );
    await _draft(tester);
    await _tap(tester, 'Play preview');
    expect(requests.single.speech, 'ack mee');
    var cancelled = false;
    unawaited(requests.single.cancelled.then((_) => cancelled = true));
    await _tap(tester, 'Stop preview');
    expect(cancelled, isTrue);
    await _tap(tester, 'Play preview');
    expect(requests, hasLength(2));
    expect(requests.first.isCurrent, isFalse);
    expect(requests.last.isCurrent, isTrue);
    playback.first.completeError(StateError('/private/path/must-not-leak'));
    await tester.pumpAndSettle();
    expect(requests.last.isCurrent, isTrue);
    expect(
      find.text('Couldn’t play the on-device preview. Try again.'),
      findsNothing,
    );
    playback.last.completeError(StateError('/private/path/must-not-leak'));
    await tester.pumpAndSettle();
    expect(
      find.text('Couldn’t play the on-device preview. Try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('/private/path'), findsNothing);
    expect(store.writes, 0);
  });

  testWidgets('publishes success only after the save acknowledgement', (
    tester,
  ) async {
    final store = _Store();
    var previews = 0;
    await _open(
      tester,
      store,
      profileId: _profile,
      playPreview: (_) async {
        previews++;
      },
    );
    expect(find.text('Profile: Test voice'), findsOneWidget);
    await _draft(tester);

    final failure = store.holdWrite();
    await _tap(tester, 'Save');
    expect(store.writes, 1);
    expect(store.writtenScope, _profile);
    expect(store.writtenRules.single.spoken, 'ack mee');
    expect(store.snapshot.rulesFor(profileId: _profile), isEmpty);
    expect(
      find.text('Pronunciation rules saved on this device.'),
      findsNothing,
    );
    failure.completeError(StateError('/private/path/must-not-leak'));
    await tester.pumpAndSettle();
    expect(
      find.text('Couldn’t save pronunciation rules. Try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('/private/path'), findsNothing);

    final acknowledgement = store.holdWrite();
    await _tap(tester, 'Save');
    expect(store.writes, 2);
    expect(
      find.text('Pronunciation rules saved on this device.'),
      findsNothing,
    );
    acknowledgement.complete();
    await tester.pumpAndSettle();
    expect(
      find.text('Pronunciation rules saved on this device.'),
      findsOneWidget,
    );
    expect(
      store.snapshot.rewriteSpeech('Acme', profileId: _profile),
      'ack mee',
    );
    expect(store.snapshot.rewriteSpeech('Acme'), 'Acme');
    expect(previews, 0);
  });

  testWidgets('reopens saved rules and removes the last rule in a scope', (
    tester,
  ) async {
    final store = _Store();
    store.snapshot = store.snapshot.withRules([
      VoicePronunciationRule('Acme', 'ack mee'),
    ]);
    await _open(tester, store);
    expect(find.text('All saved voice profiles'), findsOneWidget);
    expect(find.text('Acme'), findsOneWidget);
    expect(find.text('ack mee'), findsOneWidget);
    await _tap(tester, 'Remove pronunciation rule');
    await _tap(tester, 'Save');
    expect(store.writtenScope, isNull);
    expect(store.snapshot.rulesFor(), isEmpty);
    expect(
      find.text('Pronunciation rules saved on this device.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'profile audition applies draft override and saved global rules',
    (tester) async {
      final store = _Store()
        ..snapshot = VoicePronunciationDictionary.empty.withRules([
          VoicePronunciationRule('Acme', 'global sound'),
          VoicePronunciationRule('API', 'ay pee eye'),
        ]);
      VoicePronunciationPreview? request;
      await _open(
        tester,
        store,
        profileId: _profile,
        playPreview: (preview) async {
          request = preview;
        },
      );
      await _draft(tester);
      await _enter(tester, 'Preview text (optional)', 'Acme API');
      await _tap(tester, 'Play preview');
      expect(request?.speech, 'ack mee ay pee eye.');
      expect(request?.profileId, _profile);
      expect(store.writes, 0);
    },
  );

  testWidgets('invalid drafts cannot save or dispatch local preview', (
    tester,
  ) async {
    final store = _Store();
    var plays = 0;
    await _open(
      tester,
      store,
      playPreview: (_) async {
        plays++;
      },
    );
    await _tap(tester, 'Add pronunciation rule');
    await _enter(tester, 'Word or phrase', 'Acme');
    await _tap(tester, 'Save');
    expect(
      find.text('Enter one line of text in both fields of each rule.'),
      findsOneWidget,
    );
    await _tap(tester, 'Play preview');
    expect(plays, 0);
    expect(store.writes, 0);
  });

  testWidgets('preview expansion beyond the synthesis cap never dispatches', (
    tester,
  ) async {
    final store = _Store();
    var plays = 0;
    await _open(
      tester,
      store,
      playPreview: (_) async {
        plays++;
      },
    );
    await _tap(tester, 'Add pronunciation rule');
    await _enter(tester, 'Word or phrase', 'x');
    await _enter(tester, 'How to say it', 'abcdefghij' * 9);
    await _enter(tester, 'Preview text (optional)', 'x ' * 20);
    await _tap(tester, 'Play preview');
    expect(find.text('Enter a short phrase to preview.'), findsOneWidget);
    expect(plays, 0);
    expect(store.writes, 0);
  });
}

Future<void> _open(
  WidgetTester tester,
  _Store store, {
  String? profileId,
  Future<void> Function(VoicePronunciationPreview)? playPreview,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: Strings.localizationsDelegates,
      supportedLocales: Strings.supportedLocales,
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) => VoicePronunciationEditor(
                  store: store,
                  profileId: profileId,
                  profileName: profileId == null ? null : 'Test voice',
                  playPreview: playPreview,
                ),
              ),
            ),
            child: const Text('Open editor'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open editor'));
  await tester.pumpAndSettle();
}

Future<void> _draft(WidgetTester tester) async {
  await _tap(tester, 'Add pronunciation rule');
  await _enter(tester, 'Word or phrase', 'Acme');
  await _enter(tester, 'How to say it', 'ack mee');
}

Future<void> _enter(WidgetTester tester, String label, String value) async {
  final field = find.byWidgetPredicate(
    (widget) => widget is TextField && widget.decoration?.labelText == label,
  );
  await tester.scrollUntilVisible(field, 100, scrollable: _scrollable);
  await tester.enterText(field, value);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final text = find.text(label);
  final target = text.evaluate().isEmpty ? find.byTooltip(label) : text;
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(text, 100, scrollable: _scrollable);
  } else {
    await tester.ensureVisible(target);
  }
  final found = text.evaluate().isEmpty ? target : text;
  await tester.tap(found.hitTestable());
  await tester.pumpAndSettle();
}

Finder get _scrollable => find
    .descendant(
      of: find.byKey(const ValueKey('voice-pronunciation-list')),
      matching: find.byType(Scrollable),
    )
    .first;

// Playback is injected and the ack is held so tests can assert UI behavior;
// real I/O and fresh-store readback are exercised by the store test.
class _Store extends VoicePronunciationStore {
  _Store() : super(rootProvider: () async => throw StateError('unused'));

  VoicePronunciationDictionary snapshot = VoicePronunciationDictionary.empty;
  Completer<void>? _pending;
  int writes = 0;
  String? writtenScope;
  List<VoicePronunciationRule> writtenRules = const [];

  Completer<void> holdWrite() => _pending = Completer<void>();

  @override
  Future<VoicePronunciationDictionary> load() async => snapshot;

  @override
  Future<VoicePronunciationDictionary> replaceRules(
    List<VoicePronunciationRule> rules, {
    String? profileId,
  }) async {
    writes++;
    writtenScope = profileId;
    writtenRules = List.of(rules);
    final pending = _pending;
    _pending = null;
    await pending?.future;
    snapshot = snapshot.withRules(rules, profileId: profileId);
    return snapshot;
  }
}
