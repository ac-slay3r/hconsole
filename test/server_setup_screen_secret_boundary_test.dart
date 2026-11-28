import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/onboarding/server_setup_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/server_setup_generator.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _host(Widget child) => MaterialApp(
  locale: const Locale('es'),
  theme: AppTheme.fromId('dark'),
  localizationsDelegates: Strings.localizationsDelegates,
  supportedLocales: Strings.supportedLocales,
  home: child,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'wizard guidance keeps secrets and commands out of the help prompt',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final manager = await ConnectionManager.create(prefs);

      await tester.pumpWidget(_host(ServerSetupScreen(connManager: manager)));
      await tester.pumpAndSettle();
      final start = find.byKey(const ValueKey('wizard-start'));
      await tester.ensureVisible(start);
      await tester.tap(start);
      await tester.pumpAndSettle();

      expect(find.text('Step 2 of 3: Prepare your server'), findsOneWidget);

      final scrollable = find.byType(Scrollable).first;
      final guidanceToggle = find.byKey(const ValueKey('wizard-agent-help'));
      await tester.scrollUntilVisible(
        guidanceToggle,
        180,
        scrollable: scrollable,
      );
      await tester.ensureVisible(guidanceToggle);
      await tester.pumpAndSettle();
      await tester.tap(guidanceToggle.hitTestable());
      await tester.pumpAndSettle();

      final guidance = ServerSetupGenerator.agentPromptFor(
        ServerHostPlatform.linux,
      );
      expect(find.text(guidance), findsOneWidget);
      expect(guidance, contains('Do not run commands'));
      expect(
        guidance,
        contains('Do not retrieve links, QR codes, tokens, keys'),
      );
      expect(guidance, contains('Never ask the owner to paste them into chat'));
      expect(guidance, isNot(contains(ServerSetupGenerator.setupCommand)));
      expect(guidance, isNot(contains('hermes://pair')));

      final next = find.byKey(const ValueKey('wizard-ready'));
      await tester.scrollUntilVisible(next, 180, scrollable: scrollable);
      await tester.tap(next);
      await tester.pumpAndSettle();
      final secretWarning = find.byKey(
        const ValueKey('setup-pairing-secret-at-entry'),
      );
      expect(secretWarning, findsOneWidget);
      expect(
        find.textContaining('contain your Gateway API key'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('wizard-paste')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
