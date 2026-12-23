import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/splash_screen.dart';
import 'package:hermes_android/core/widgets/startup_snark.dart';

void main() {
  test(
    'every Snark orientation restores the reflector and turns the glider',
    () {
      for (var orientation = 0; orientation < 8; orientation++) {
        final route = SnarkRoute(orientation, 0);
        Set<(int, int)> fixed(int frame) => {
          for (final p in route.cellsAt(frame))
            if (p.fixed) (p.row, p.col),
        };
        (int, int) movingSum(int frame) {
          final moving = route.cellsAt(frame).where((p) => !p.fixed).toList();
          expect(moving, hasLength(5));
          return moving.fold((
            0,
            0,
          ), (sum, p) => (sum.$1 + p.row, sum.$2 + p.col));
        }

        final a = movingSum(0);
        final b = movingSum(4);
        final c = movingSum(112);
        final d = movingSum(116);
        expect(fixed(0), hasLength(49));
        expect(fixed(120), fixed(0));
        final incoming = (b.$1 - a.$1, b.$2 - a.$2);
        final outgoing = (d.$1 - c.$1, d.$2 - c.$2);
        expect(incoming.$1.abs() + incoming.$2.abs(), 10);
        expect(outgoing.$1.abs() + outgoing.$2.abs(), 10);
        expect(incoming.$1 * outgoing.$1 + incoming.$2 * outgoing.$2, 0);
      }
    },
  );

  test('random route chooses from supported orientations and entry points', () {
    final random = Random(37);
    final routes = List.generate(256, (_) => SnarkRoute.random(random));
    expect(routes.map((r) => r.orientation).toSet(), {0, 1, 2, 3, 4, 5, 6, 7});
    expect(routes.map((r) => r.start).toSet(), {0, 8, 16});
  });

  testWidgets('reduced motion shows a still and honors readiness', (
    tester,
  ) async {
    var complete = false;
    Widget app(bool ready) => MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: SplashScreen(ready: ready, onDone: () => complete = true),
    );
    await tester.pumpWidget(app(false));
    StartupSnarkPainter painter() =>
        tester
                .widget<CustomPaint>(find.byKey(const ValueKey('splash-snark')))
                .painter!
            as StartupSnarkPainter;
    expect(painter().generation, SnarkRoute.lastGeneration);
    await tester.pump(const Duration(milliseconds: 500));
    expect(painter().generation, SnarkRoute.lastGeneration);
    expect(complete, false);
    await tester.pumpWidget(app(true));
    expect(complete, true);
  });
}
