import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/screens/settings_screen.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/dock_preferences_store.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final controller = DockPreferencesController.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async => call.method == 'readAll' ? <String, String>{} : null,
        );
  });

  tearDown(() async {
    // El controlador es un singleton de proceso: se devuelve al valor por
    // defecto para no filtrar estado entre tests.
    await controller.setUseDock(true);
  });

  testWidgets(
    'Settings list clears the dock and keeps only the OS inset without it',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 640);
      tester.view.padding = const FakeViewPadding(bottom: 24);
      addTearDown(tester.view.reset);
      final manager = await ConnectionManager.create(
        await SharedPreferences.getInstance(),
      );
      final connection = SavedConnection(
        id: 'dock-reservation-qa',
        label: 'QA',
        host: '127.0.0.1',
        port: 8642,
        apiKey: '',
      );
      await controller.ensureLoaded();

      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('es'),
          theme: AppTheme.fromId('dark'),
          localizationsDelegates: Strings.localizationsDelegates,
          supportedLocales: Strings.supportedLocales,
          home: SettingsScreen(connection: connection, connManager: manager),
        ),
      );
      await tester.pump();

      final list = find.byType(ListView).first;
      final bar = find.byKey(const ValueKey('general-mode-floating-dock'));
      expect(tester.getRect(list).bottom, tester.getRect(bar).top);

      expect(
        tester
            .widget<ListView>(list)
            .padding!
            .resolve(TextDirection.ltr)
            .bottom,
        0,
      );

      await controller.setUseDock(false);
      await tester.pump();
      expect(tester.getRect(list).bottom, 616);
      expect(bar, findsNothing);
    },
  );
}
