import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/instance_edit_screen.dart';
import 'package:hermes_android/core/screens/onboarding/server_setup_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> openWizard(
  WidgetTester tester, {
  VoidCallback? onDone,
  Locale? locale = const Locale('en'),
}) async {
  SharedPreferences.setMockInitialValues({});
  final manager = await ConnectionManager.create(
    await SharedPreferences.getInstance(),
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.fromId('dark'),
      locale: locale,
      localizationsDelegates: Strings.localizationsDelegates,
      supportedLocales: Strings.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push<void>(
              MaterialPageRoute(
                builder: (_) =>
                    ServerSetupScreen(connManager: manager, onDone: onDone),
              ),
            ),
            child: const Text('Open wizard'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open wizard'));
  await tester.pumpAndSettle();
}

Future<void> press(WidgetTester tester, String id) async {
  final target = find.byKey(ValueKey(id));
  await tester.scrollUntilVisible(
    target,
    120,
    scrollable: find.byType(Scrollable).first,
  );
  await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('server preparation and pairing are separate reusable steps', (
    tester,
  ) async {
    await openWizard(tester);
    expect(find.text('Set up hconsole'), findsOneWidget);
    expect(find.byKey(const ValueKey('wizard-copy-setup')), findsNothing);
    expect(find.byKey(const ValueKey('wizard-scan')), findsNothing);

    await press(tester, 'wizard-start');
    expect(find.textContaining('Hermes Gateway and Dashboard'), findsOneWidget);
    expect(find.textContaining('Mobile Bridge'), findsNothing);
    expect(find.byKey(const ValueKey('wizard-copy-setup')), findsOneWidget);
    expect(find.byKey(const ValueKey('wizard-private-output')), findsOneWidget);
    expect(find.byKey(const ValueKey('wizard-scan')), findsNothing);
    await press(tester, 'wizard-guided');
    expect(find.byKey(const ValueKey('wizard-copy-guide')), findsOneWidget);
    expect(find.byKey(const ValueKey('wizard-copy-setup')), findsNothing);

    await press(tester, 'wizard-ready');
    expect(find.text('Step 3 of 3: Pair and check'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('setup-pairing-secret-at-entry')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('wizard-scan')), findsOneWidget);
    await press(tester, 'wizard-back');
    expect(find.byKey(const ValueKey('wizard-copy-guide')), findsOneWidget);
  });

  testWidgets(
    'copying setup never starts a server action or advances pairing',
    (tester) async {
      final clipboard = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      await openWizard(tester);
      await press(tester, 'wizard-start');
      await press(tester, 'wizard-copy-setup');
      expect(clipboard.single, contains('sha256sum -c -'));
      expect(clipboard.single, endsWith(' --setup --show-link\n)'));
      expect(find.byKey(const ValueKey('wizard-scan')), findsNothing);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.text('Step 2 of 3: Prepare your server'), findsOneWidget);
      await press(tester, 'wizard-guided');
      await press(tester, 'wizard-copy-guide');
      expect(clipboard.last, endsWith(' --guide\n)'));
      expect(clipboard.last, isNot(contains('raw.githubusercontent.com')));
    },
  );

  testWidgets('an existing server can skip setup and use manual entry', (
    tester,
  ) async {
    var completions = 0;
    await openWizard(tester, onDone: () => completions++);
    await press(tester, 'wizard-existing');
    expect(find.text('Step 3 of 3: Pair and check'), findsOneWidget);
    expect(find.byKey(const ValueKey('wizard-copy-setup')), findsNothing);
    await press(tester, 'wizard-manual');
    expect(find.byType(InstanceEditScreen), findsOneWidget);
    Navigator.of(tester.element(find.byType(InstanceEditScreen))).pop(true);
    await tester.pumpAndSettle();
    expect(find.text('Server saved'), findsOneWidget);
    expect(completions, 0);
    await press(tester, 'wizard-done');
    expect(find.text('Open wizard'), findsOneWidget);
    expect(completions, 1);
  });

  testWidgets('system back returns from skipped pairing to readiness', (
    tester,
  ) async {
    await openWizard(tester);
    await press(tester, 'wizard-existing');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Step 1 of 3: Get ready'), findsOneWidget);
    expect(find.byType(ServerSetupScreen), findsOneWidget);
  });

  testWidgets('Spanish locale keeps wizard steps in English', (tester) async {
    final dispatcher = tester.binding.platformDispatcher;
    dispatcher.localesTestValue = const [Locale('es')];
    addTearDown(dispatcher.clearLocalesTestValue);
    await openWizard(tester, locale: null);
    expect(
      Localizations.localeOf(tester.element(find.byType(ServerSetupScreen))),
      const Locale('es'),
    );
    expect(find.text('Set up hconsole'), findsOneWidget);
    await press(tester, 'wizard-start');
    expect(find.text('Step 2 of 3: Prepare your server'), findsOneWidget);
    await press(tester, 'wizard-ready');
    expect(find.text('Step 3 of 3: Pair and check'), findsOneWidget);
  });
}
