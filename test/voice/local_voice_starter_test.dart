import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/local_voice_starter_picker.dart';
import 'package:hermes_android/core/services/voice/local_voice_profile.dart';
import 'package:hermes_android/core/services/voice/local_voice_starter.dart';

const _path = 'assets/voice_starters/field_notes.wav';
const _transcript =
    'Morning light fell across the workbench. '
    'I checked the map, packed a blue pencil, and walked toward the river.';
const _loadFailure =
    'Could not load the built-in starter. Try again or go back.';

class _StarterBundle extends CachingAssetBundle {
  _StarterBundle(this.read);
  final Future<ByteData> Function() read;
  final keys = <String>[];

  @override
  Future<ByteData> load(String key) {
    keys.add(key);
    return read();
  }
}

Future<void> _open(
  WidgetTester tester,
  _StarterBundle bundle,
  List<VoiceStarterSelection?> results,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => results.add(
              await showLocalVoiceStarterPicker(
                context,
                library: LocalVoiceStarterLibrary(bundle: bundle),
              ),
            ),
            child: const Text('Open starter picker'),
          ),
        ),
      ),
    ),
  );
  await _reopen(tester);
}

Future<void> _reopen(WidgetTester tester) async {
  await tester.tap(find.text('Open starter picker'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ByteData wav;
  setUpAll(() async {
    wav = await rootBundle.load(_path);
  });

  test('every variation keeps the pinned reference and script', () async {
    // Simulate a ByteData view with unrelated bytes before and after the WAV.
    final buffer = Uint8List(wav.lengthInBytes + 6)
      ..setAll(3, Uint8List.sublistView(wav));
    final data = ByteData.sublistView(buffer, 3, 3 + wav.lengthInBytes);
    final bundle = _StarterBundle(() async => data);
    final library = LocalVoiceStarterLibrary(bundle: bundle);
    final tunings = <VoiceProfileTuning>{};
    for (final variation in VoiceStarterVariation.values) {
      final selection = await library.load(variation);
      expect(selection.variation, variation);
      expect(selection.transcript, _transcript);
      expect(selection.suggestedName, contains('Field Notes'));
      expect(selection.wav, Uint8List.sublistView(wav));
      expect(selection.tuning.isValid, isTrue);
      tunings.add(selection.tuning);
      // A draft owns its bytes; mutation must not poison the next draft.
      selection.wav[0] = 0;
    }
    expect(tunings, hasLength(3));
    expect(tunings, contains(const VoiceProfileTuning()));
    expect(bundle.keys, List.filled(3, _path));
  });

  test('a structurally valid replacement WAV is not accepted', () async {
    final changed = Uint8List.fromList(Uint8List.sublistView(wav));
    changed[45] ^= 1;
    final bundle = _StarterBundle(() async => ByteData.sublistView(changed));
    await expectLater(
      LocalVoiceStarterLibrary(
        bundle: bundle,
      ).load(VoiceStarterVariation.balanced),
      throwsFormatException,
    );
    expect(bundle.keys, [_path]);
  });

  testWidgets('choice does not read or return audio until Continue', (
    tester,
  ) async {
    final bundle = _StarterBundle(() async => wav);
    final drafts = <VoiceStarterSelection?>[];
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 450);
    tester.platformDispatcher.textScaleFactorTestValue = 1.7;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _open(tester, bundle, drafts);
    expect(find.text('Starter voice'), findsOneWidget);
    final measured = find.text('Measured').hitTestable();
    await tester.scrollUntilVisible(measured, 100);
    await tester.tap(measured);
    await tester.pumpAndSettle();
    expect(bundle.keys, isEmpty);
    expect(drafts, isEmpty);

    final next = find.text('Continue').hitTestable();
    await tester.scrollUntilVisible(next, 100);
    await tester.tap(next);
    await tester.pumpAndSettle();
    final draft = drafts.single!;
    expect(draft.variation, VoiceStarterVariation.measured);
    expect(draft.tuning.pace, lessThan(1));
    expect(draft.transcript, _transcript);
    expect(draft.wav, Uint8List.sublistView(wav));
    expect(bundle.keys, [_path]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Back abandons a held load and a reopened picker owns its result',
    (tester) async {
      final stale = Completer<ByteData>();
      final fresh = Completer<ByteData>();
      var request = 0;
      final bundle = _StarterBundle(
        () => (++request == 1 ? stale : fresh).future,
      );
      final drafts = <VoiceStarterSelection?>[];
      await _open(tester, bundle, drafts);
      await tester.tap(find.text('Continue').hitTestable());
      await tester.pump();
      expect(bundle.keys, [_path]);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(drafts, [null]);
      await _reopen(tester);
      await tester.tap(find.text('Brisk').hitTestable());
      await tester.tap(find.text('Continue').hitTestable());
      await tester.pump();
      stale.complete(wav);
      await tester.pump();
      expect(drafts, [null]);
      expect(find.text('Starter voice'), findsOneWidget);
      fresh.complete(wav);
      await tester.pumpAndSettle();
      expect(drafts, hasLength(2));
      expect(drafts.last?.variation, VoiceStarterVariation.brisk);
    },
  );

  testWidgets('unavailable asset stays on the picker and can be retried', (
    tester,
  ) async {
    var request = 0;
    final bundle = _StarterBundle(() async {
      if (++request == 1) throw StateError('private path should not be shown');
      return wav;
    });
    final drafts = <VoiceStarterSelection?>[];
    await _open(tester, bundle, drafts);
    await tester.tap(find.text('Continue').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text(_loadFailure), findsOneWidget);
    expect(find.textContaining('private path'), findsNothing);
    expect(drafts, isEmpty);
    await tester.tap(find.text('Continue').hitTestable());
    await tester.pumpAndSettle();
    expect(drafts.single?.tuning.isNeutral, isTrue);
    expect(bundle.keys, [_path, _path]);
  });
}
