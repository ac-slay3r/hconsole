import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/tools_hub_screen.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

const _channel = MethodChannel('hermes/local_vision');
const _vision = ValueKey('tool-live-vision');

Future<void> _pumpHub(WidgetTester tester) => tester.pumpWidget(
  MaterialApp(
    theme: AppTheme.fromId('dark'),
    localizationsDelegates: Strings.localizationsDelegates,
    supportedLocales: Strings.supportedLocales,
    home: const ToolsHubScreen(destinations: []),
  ),
);

void main() {
  testWidgets('Vision launches explicitly without a saved instance or input', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    await _pumpHub(tester);
    expect(find.byKey(_vision), findsOneWidget);
    expect(calls, isEmpty);
    await tester.enterText(find.byKey(const ValueKey('tools-search')), 'xyz');
    await tester.pump();
    expect(find.byKey(_vision), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('tools-search')),
      'vision',
    );
    await tester.pump();
    await tester.tap(find.byKey(_vision));
    await tester.pump();
    expect(calls.single.method, 'open');
    expect(calls.single.arguments, isNull);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('Vision is hidden on targets without the native launcher', (
    tester,
  ) async {
    await _pumpHub(tester);
    expect(find.byKey(_vision), findsNothing);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));

  testWidgets('Native failure shows an error and allows a retry', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    var calls = 0;
    messenger.setMockMethodCallHandler(_channel, (_) async {
      calls++;
      if (calls == 1) throw PlatformException(code: 'launch_failed');
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    await _pumpHub(tester);
    await tester.tap(find.byKey(_vision));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Could not open live vision.'), findsOneWidget);
    await tester.tap(find.byKey(_vision));
    await tester.pump();
    expect(calls, 2);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));
}
