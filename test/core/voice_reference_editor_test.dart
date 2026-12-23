import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/voice_reference_editor.dart';
import 'package:hermes_android/core/services/voice/voice_reference_edit.dart';

Uint8List _wav(int frames, {int rate = 16000, int Function(int)? sample}) {
  final wav = Uint8List(44 + frames * 2);
  final data = ByteData.sublistView(wav)
    ..setUint32(0, 0x52494646)
    ..setUint32(4, wav.length - 8, Endian.little)
    ..setUint32(8, 0x57415645)
    ..setUint32(12, 0x666d7420)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(36, 0x64617461)
    ..setUint32(40, frames * 2, Endian.little);
  for (var i = 0; i < frames; i++) {
    data.setInt16(44 + i * 2, sample?.call(i) ?? 8000, Endian.little);
  }
  return wav;
}

int _sample(Uint8List wav, int frame) =>
    ByteData.sublistView(wav).getInt16(44 + frame * 2, Endian.little);

Future<List<Uint8List?>> _openEditor(
  WidgetTester tester,
  Uint8List wav, {
  Future<void> Function(Uint8List)? play,
  Future<void> Function()? stop,
}) async {
  final results = <Uint8List?>[];
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async => results.add(
              await showVoiceReferenceEditor(
                context,
                wav: wav,
                play: play ?? (_) async {},
                stop: stop ?? () async {},
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return results;
}

void main() {
  test('copies sample-exact trim frames without touching either input', () {
    final wav = _wav(32000, sample: (i) => i - 16000);
    final original = Uint8List.fromList(wav);
    final edit = VoiceReferenceEdit(wav);
    final trimmed = edit.render(start: 195, end: 195 + 16027);
    expect(trimmed.length, 44 + 16027 * 2);
    expect(_sample(trimmed, 0), _sample(original, 195));
    expect(_sample(trimmed, 16026), _sample(original, 195 + 16026));
    expect(wav, original);
    wav.fillRange(44, wav.length, 0);
    expect(edit.render(start: 0, end: 32000), original);
    trimmed.fillRange(44, trimmed.length, 0);
    expect(edit.render(start: 0, end: 32000), original);
  });

  test(
    'rejects malformed input, oversized bytes and low-rate overduration',
    () {
      expect(() => VoiceReferenceEdit(Uint8List(44)), throwsFormatException);
      expect(
        () => VoiceReferenceEdit(Uint8List(3000000)),
        throwsFormatException,
      );
      expect(
        () => VoiceReferenceEdit(_wav(30 * 16000 + 1)),
        throwsFormatException,
      );
      final maximum = VoiceReferenceEdit(_wav(30 * 48000, rate: 48000));
      expect(maximum.frameCount, 30 * 48000);
    },
  );

  test('rejects negative, inverted, out-of-bounds and too-short trims', () {
    final edit = VoiceReferenceEdit(_wav(32000));
    for (final (start, end) in [
      (-1, 16000),
      (5, 4),
      (0, 32001),
      (0, 15999),
      (9223372036854755807, -9223372036854775807),
    ]) {
      expect(
        () => edit.render(start: start, end: end),
        throwsA(allOf(isA<ArgumentError>(), isNot(isA<RangeError>()))),
      );
    }
  });

  testWidgets('Back discards the draft, even after moving a trim handle', (
    tester,
  ) async {
    final results = await _openEditor(tester, _wav(32000));
    final slider = find.byKey(const ValueKey('voice-reference-trim-start'));
    tester.widget<Slider>(slider).onChanged!(4000);
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(results, [null]);
  });

  testWidgets('explicit Use returns only the selected draft recording', (
    tester,
  ) async {
    final wav = _wav(32000, sample: (frame) => 4000 + frame ~/ 8);
    final results = await _openEditor(tester, wav);
    expect(results, isEmpty);
    final slider = find.byKey(const ValueKey('voice-reference-trim-start'));
    tester.widget<Slider>(slider).onChanged!(4000);
    await tester.pump();
    final use = find.text('Use edited recording');
    await tester.scrollUntilVisible(use, 120);
    await tester.tap(use);
    await tester.pumpAndSettle();
    final result = results.single!;
    expect(result.length, 44 + 28000 * 2);
    expect(_sample(result, 0), _sample(wav, 4000));
  });

  test('signed peaks retain a clip spike and locate long quiet by frame', () {
    final edit = VoiceReferenceEdit(
      _wav(
        32000,
        sample: (i) {
          if (i == 160) return -32768;
          if (i >= 8000 && i < 17600) return 100;
          if (i >= 20000 && i < 26000) return 100;
          return 4000;
        },
      ),
    );
    final analysis = edit.analysis;
    expect(analysis.peaks, hasLength(160));
    expect(analysis.peaks.first, (low: -32768, high: 4000, clipped: true));
    expect(analysis.clippedFrames, 1);
    expect(analysis.silences, [(start: 8000, end: 17600)]);
    expect(() => analysis.peaks.clear(), throwsUnsupportedError);
  });

  test(
    'scrub excerpt independently caps duration and starts at an exact frame',
    () {
      final edit = VoiceReferenceEdit(
        _wav(96000, sample: (i) => 4000 + i % 100),
      );
      final excerpt = edit.scrub(start: 16079, end: 96000);
      expect(excerpt.length, 44 + 3 * 16000 * 2);
      expect(_sample(excerpt, 0), 4079);
      expect(_sample(excerpt, 3 * 16000 - 1), 4078);
      expect(() => edit.scrub(start: 4, end: 4), throwsArgumentError);
    },
  );

  testWidgets('waveform shows issues and plays a bounded excerpt from a tap', (
    tester,
  ) async {
    final played = <Uint8List>[];
    final wav = _wav(
      128000,
      sample: (i) {
        if (i == 0) return 32767;
        if (i >= 8000 && i < 17600) return 0;
        return 2000 + i ~/ 16;
      },
    );
    final results = await _openEditor(
      tester,
      wav,
      play: (clip) async {
        played.add(clip);
      },
    );
    expect(find.text('Possible clipping: 1 sample'), findsOneWidget);
    expect(find.text('Quiet sections (0.5 s or longer): 1'), findsOneWidget);
    final waveform = find.byKey(const ValueKey('voice-reference-waveform'));
    await tester.tapAt(tester.getCenter(waveform));
    await tester.pump();
    expect(played.single.length, 44 + 3 * 16000 * 2);
    expect(_sample(played.single, 0), _sample(wav, 64000));
    await tester.dragFrom(tester.getCenter(waveform), Offset(-100, 0));
    await tester.pump();
    expect(played, hasLength(2));
    expect(_sample(played.last, 0), lessThan(_sample(played.first, 0)));
    expect(results, isEmpty);
  });

  testWidgets('Back stops a pending preview and ignores its late failure', (
    tester,
  ) async {
    final held = Completer<void>();
    var stops = 0;
    final results = await _openEditor(
      tester,
      _wav(32000),
      play: (_) => held.future,
      stop: () async => stops++,
    );
    await tester.tap(find.text('Play selection'));
    await tester.pump();
    expect(find.text('Stop preview').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    // The lease is retired on pop, before the outgoing route is disposed.
    expect(stops, 1);
    held.completeError(StateError('private path'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(results, [null]);
  });

  testWidgets(
    'background revokes preview; a fresh tap is required after resume',
    (tester) async {
      final held = Completer<void>();
      var starts = 0;
      var stops = 0;
      await _openEditor(
        tester,
        _wav(32000),
        play: (_) => ++starts == 1 ? held.future : Future<void>.value(),
        stop: () async => stops++,
      );
      await tester.tap(find.text('Play selection'));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      held.completeError(StateError('private path'));
      await tester.pump();
      expect(stops, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('Could not play the recording.'), findsNothing);
      expect(starts, 1);
      await tester.tap(find.text('Play selection'));
      await tester.pump();
      expect(starts, 2);
    },
  );

  test(
    'optional level adjustment is bounded and never boosts very quiet audio',
    () {
      final moderate = VoiceReferenceEdit(
        _wav(16000, sample: (i) => i.isEven ? -8000 : 8000),
      );
      final boosted = moderate.render(start: 0, end: 16000, adjustLevel: true);
      expect(_sample(boosted, 0), -12000);
      expect(_sample(boosted, 1), 12000);
      expect(boosted.length, moderate.original().length);
      expect(_sample(moderate.original(), 1), 8000);

      final loud = VoiceReferenceEdit(
        _wav(16000, sample: (i) => i.isEven ? -32768 : 32767),
      );
      final attenuated = loud.render(start: 0, end: 16000, adjustLevel: true);
      expect(_sample(attenuated, 0), -24576);
      expect(_sample(attenuated, 1), 24575);

      final quiet = VoiceReferenceEdit(_wav(16000, sample: (_) => 128));
      expect(
        quiet.render(start: 0, end: 16000, adjustLevel: true),
        quiet.original(),
      );
    },
  );

  testWidgets(
    'level adjustment is explicit and auditions the same cut before and after',
    (tester) async {
      final played = <Uint8List>[];
      final results = await _openEditor(
        tester,
        _wav(32000),
        play: (clip) async {
          played.add(clip);
        },
      );
      tester
          .widget<Slider>(
            find.byKey(const ValueKey('voice-reference-trim-start')),
          )
          .onChanged!(4000);
      await tester.pump();
      final adjustment = find.text('Gentle level adjustment');
      await tester.ensureVisible(adjustment);
      await tester.tap(adjustment);
      await tester.pumpAndSettle();
      expect(played, isEmpty);
      expect(results, isEmpty);
      for (final label in ['Play before', 'Play after']) {
        final button = find.text(label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }
      expect(played.first.length, 44 + 28000 * 2);
      expect(played.last.length, played.first.length);
      expect(_sample(played.first, 0), 8000);
      expect(_sample(played.last, 0), 12000);
      final use = find.text('Use edited recording');
      await tester.scrollUntilVisible(use, 120);
      await tester.tap(use);
      await tester.pumpAndSettle();
      expect(results.single, played.last);
    },
  );

  testWidgets('a trim that keeps only quiet audio cannot be used', (
    tester,
  ) async {
    final results = await _openEditor(
      tester,
      _wav(32000, sample: (i) => i < 16000 ? 8000 : 100),
    );
    tester
        .widget<Slider>(
          find.byKey(const ValueKey('voice-reference-trim-start')),
        )
        .onChanged!(16000);
    await tester.pump();
    final use = find.text('Use edited recording');
    await tester.scrollUntilVisible(use, 120);
    await tester.tap(use);
    await tester.pumpAndSettle();
    expect(
      find.text('The selection is too quiet. Keep more of the recording.'),
      findsOneWidget,
    );
    expect(results, isEmpty);
  });

  testWidgets('a replacement waiting on Stop cannot play after Back', (
    tester,
  ) async {
    final first = Completer<void>();
    final stopping = Completer<void>();
    var starts = 0;
    final results = await _openEditor(
      tester,
      _wav(32000),
      play: (_) => ++starts == 1 ? first.future : Future<void>.value(),
      stop: () => stopping.future,
    );
    await tester.tap(find.text('Play selection'));
    await tester.pump();
    await tester.tap(find.text('Play selection'));
    await tester.pump();
    expect(starts, 1);
    await tester.binding.handlePopRoute();
    stopping.complete();
    first.complete();
    await tester.pumpAndSettle();
    expect(starts, 1);
    expect(results, [null]);
  });

  testWidgets('covering the editor revokes audio before it can resume', (
    tester,
  ) async {
    final held = Completer<void>();
    var stops = 0;
    var starts = 0;
    await _openEditor(
      tester,
      _wav(32000),
      play: (_) => ++starts == 1 ? held.future : Future<void>.value(),
      stop: () async => stops++,
    );
    await tester.tap(find.text('Play selection'));
    await tester.pump();
    final navigator = Navigator.of(
      tester.element(find.text('Edit reference recording')),
    );
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('Cover'))),
      ),
    );
    expect(stops, 1);
    navigator.pop();
    held.completeError(StateError('private path'));
    await tester.pumpAndSettle();
    expect(find.text('Could not play the recording.'), findsNothing);
    expect(starts, 1);
    await tester.tap(find.text('Play selection'));
    await tester.pump();
    expect(starts, 2);
  });

  testWidgets(
    'compact large-text editor clamps a dragged trim handle to one second',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(340, 540));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final wav = _wav(88200, rate: 44100, sample: (i) => 1000 + i ~/ 8);
      final results = await _openEditor(tester, wav);
      final start = find.byKey(const ValueKey('voice-reference-trim-start'));
      await tester.scrollUntilVisible(start, 120);
      expect(tester.widget<Slider>(start).value, 0);
      final sliderBounds = tester.getRect(start);
      await tester.dragFrom(
        sliderBounds.centerLeft + const Offset(24, 0),
        const Offset(300, 0),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Slider>(start).value, 44100);
      final use = find.text('Use edited recording');
      await tester.scrollUntilVisible(use, 120);
      expect(use.hitTestable(), findsOneWidget);
      await tester.tap(use);
      await tester.pumpAndSettle();
      expect(results.single!.length, 44 + 44100 * 2);
      expect(_sample(results.single!, 0), _sample(wav, 44100));
    },
  );
}
