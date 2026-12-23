import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/splash_screen.dart';
import 'package:hermes_android/core/theme/app_theme.dart';

void main() {
  testWidgets('ready startup does not wait for the Snark animation', (
    tester,
  ) async {
    var completions = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.fromId('amber'),
        home: SplashScreen(onDone: () => completions++),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(completions, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(completions, 1);
  });

  testWidgets('pending startup displays the new hconsole opening screen', (
    tester,
  ) async {
    ValueNotifier<double> progress = ValueNotifier(0.42);
    addTearDown(progress.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.fromId('crimson'),
        home: SplashScreen(
          ready: false,
          progress: progress,
          onDone: () => fail('not ready'),
        ),
      ),
    );
    expect(find.text('hconsole'), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(find.byKey(const ValueKey('splash-snark')), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
  });
}
