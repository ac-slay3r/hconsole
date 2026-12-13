import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/dock_config.dart';
import 'package:hermes_android/core/services/connection_manager.dart';
import 'package:hermes_android/core/services/dock_preferences_store.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/core/widgets/dock_style.dart';
import 'package:hermes_android/core/widgets/general_dock_shell.dart';
import 'package:hermes_android/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final prefs = DockPreferencesController.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await prefs.ensureLoaded();
    await prefs.setUseDock(true);
    await prefs.updateGeneral(
      (_) => DockProfileConfig.defaultGeneral(),
      persist: false,
    );
  });

  testWidgets('dock must not overlap the final settings action after scroll', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.reset);
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    const last = ValueKey('last-action');
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        theme: AppTheme.fromId('dark'),
        home: Scaffold(
          appBar: AppBar(title: const Text('Voice fixture')),
          body: GeneralDockShell(
            connection: SavedConnection(
              id: 'fixture',
              label: 'Fixture',
              host: 'hermes.invalid',
              port: 8642,
              apiKey: 'test-only',
            ),
            connManager: manager,
            body: ListView(
              controller: scroll,
              padding: const EdgeInsets.only(bottom: 28),
              children: [
                const SizedBox(height: 900),
                Center(
                  child: SizedBox(
                    width: 200,
                    height: 48,
                    child: ElevatedButton(
                      key: last,
                      onPressed: () => taps++,
                      child: const Text('Final action'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final bar = tester.getRect(find.byType(DockBar));
    final action = tester.getRect(find.byKey(last));
    debugPrint(
      'dock=$bar lastAction=$action centerHits=${find.byKey(last).hitTestable().evaluate().isNotEmpty}',
    );
    expect(
      action.bottom,
      lessThanOrEqualTo(bar.top),
      reason: 'final action must clear the floating dock',
    );
    expect(find.byKey(last).hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(last));
    expect(taps, 1);
  });

  Future<void> pumpShell(WidgetTester tester, Widget body) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    tester.view.padding = const FakeViewPadding(bottom: 24);
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.reset);
    final manager = await ConnectionManager.create(
      await SharedPreferences.getInstance(),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: Strings.localizationsDelegates,
        supportedLocales: Strings.supportedLocales,
        theme: AppTheme.fromId('dark'),
        home: Scaffold(
          body: GeneralDockShell(
            connection: SavedConnection(
              id: 'fixture',
              label: 'Fixture',
              host: 'hermes.invalid',
              port: 8642,
              apiKey: '',
            ),
            connManager: manager,
            body: SizedBox.expand(key: const ValueKey('body'), child: body),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  final body = find.byKey(const ValueKey('body'));
  final bar = find.byType(DockBar);

  testWidgets(
    'body ends at the bar in flat and floating styles without doubling the inset',
    (tester) async {
      const safe = ValueKey('safe');
      await pumpShell(
        tester,
        const SafeArea(child: SizedBox.expand(key: safe)),
      );
      for (final depth in [DockDepth.flat, DockDepth.floating]) {
        await prefs.updateGeneral(
          (profile) =>
              profile.copyWith(style: profile.style.copyWith(depth: depth)),
          persist: false,
        );
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(bar).dy, depth == DockDepth.flat ? 556 : 550);
        expect(tester.getBottomLeft(body).dy, tester.getTopLeft(bar).dy);
        expect(
          tester.getBottomLeft(find.byKey(safe)).dy,
          tester.getTopLeft(bar).dy,
        );
      }
    },
  );

  testWidgets(
    'disabling the dock preserves the body, focus, and scroll offset',
    (tester) async {
      final scroll = ScrollController();
      final focus = FocusNode();
      addTearDown(scroll.dispose);
      addTearDown(focus.dispose);
      await pumpShell(
        tester,
        ListView(
          controller: scroll,
          children: [
            const SizedBox(height: 150),
            TextField(focusNode: focus),
            const SizedBox(height: 900),
          ],
        ),
      );
      await tester.enterText(find.byType(TextField), 'Keep this draft');
      scroll.jumpTo(100);
      await tester.pumpAndSettle();
      final position = scroll.position;
      await prefs.setUseDock(false);
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(tester.getBottomLeft(body).dy, 640);
      expect(scroll.position, same(position));
      expect(scroll.offset, 100);
      expect(focus.hasFocus, isTrue);
      expect(find.text('Keep this draft'), findsOneWidget);
    },
  );

  testWidgets('a profile with no available items leaves no bar or gap', (
    tester,
  ) async {
    await pumpShell(tester, const SizedBox());
    await prefs.updateGeneral(
      (profile) => profile.copyWith(
        items: [
          for (final item in profile.items) item.copyWith(visible: false),
        ],
      ),
      persist: false,
    );
    await tester.pumpAndSettle();
    expect(bar, findsNothing);
    expect(tester.getBottomLeft(body).dy, 640);
  });

  testWidgets('IME releases the dock space and restores it on dismissal', (
    tester,
  ) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await pumpShell(
      tester,
      Align(
        alignment: Alignment.topCenter,
        child: TextField(focusNode: focus),
      ),
    );
    await tester.tap(find.byType(TextField));
    tester.view.viewInsets = const FakeViewPadding(bottom: 270);
    tester.view.padding = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(body).dy, 370);
    expect(bar.hitTestable(), findsNothing);
    expect(focus.hasFocus, isTrue);
    tester.view.viewInsets = const FakeViewPadding();
    tester.view.padding = const FakeViewPadding(bottom: 24);
    await tester.pumpAndSettle();
    expect(bar.hitTestable(), findsOneWidget);
    expect(tester.getBottomLeft(body).dy, tester.getTopLeft(bar).dy);
    expect(focus.hasFocus, isTrue);
  });
}
