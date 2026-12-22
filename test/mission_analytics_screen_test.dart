import 'package:flutter/material.dart';
import 'support/design_shots.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/session.dart';
import 'package:hermes_android/core/screens/mission_analytics_screen.dart';
import 'package:hermes_android/core/theme/app_theme.dart';
import 'package:hermes_android/l10n/app_localizations.dart';

Session row(
  String id,
  int day,
  String model,
  String owner, {
  int? input,
  int? output,
}) => Session.fromJson({
  'id': id,
  'title': id,
  'model': model,
  'profile': owner,
  'started_at': DateTime(2026, 12, day, 10).millisecondsSinceEpoch / 1000,
  'input_tokens': ?input,
  'output_tokens': ?output,
});
final rows = [
  row('Review build', 17, 'Atlas', 'dev', input: 80, output: 20),
  row('Draft', 15, 'Nova', 'lab', input: 0),
  row('Unrelated', 15, 'Hidden', 'other', input: 999),
  row('Run tests', 17, 'Nova', 'lab', input: 20, output: 5),
];
Widget host({
  Future<Map<String, dynamic>> Function(String, bool Function())? history,
  bool revoked = false,
  double scale = 1,
  List<Session>? sessions,
}) => MaterialApp(
  theme: AppTheme.fromId('amber'),
  localizationsDelegates: Strings.localizationsDelegates,
  supportedLocales: Strings.supportedLocales,
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(textScaler: TextScaler.linear(scale)),
      child: MissionAnalyticsScreen(
        history: history,
        instanceLabel: 'Test server',
        workspaceLabel: 'Workspace',
        workspaceProfiles: const {'dev', 'lab'},
        scopeChanged: revoked,
        loading: false,
        stale: false,
        unsupported: false,
        loadedAt: DateTime(2026, 12, 17, 12),
        sessions: sessions ?? rows,
      ),
    ),
  ),
);
Future<void> tap(WidgetTester tester, Finder f) async {
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f.hitTestable());
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'tap a start bar for its local sessions, including empty intervals',
    (tester) async {
      await tester.pumpWidget(host());
      await tester.pumpAndSettle();
      expect(find.text('Recorded sessions by start date'), findsOneWidget);
      final chart = find.byKey(const ValueKey('start-bars'));
      await tester.ensureVisible(chart);
      await tester.pumpAndSettle();
      final rect = tester.getRect(chart);
      await tester.tapAt(rect.center);
      await tester.pumpAndSettle();
      expect(find.text('Dec 16, 2026 · 0 starts'), findsOneWidget);
      await tap(tester, find.byTooltip('Next period'));
      expect(find.text('Dec 17, 2026 · 2 starts'), findsOneWidget);
      await tap(tester, find.text('View sessions (2)'));
      expect(find.text('Review build'), findsOneWidget);
      expect(find.text('Started Dec 17, 2026, 10:00 local'), findsNWidgets(2));
      expect(find.text('Source: not reported'), findsNWidgets(2));
      expect(find.text('Run tests'), findsOneWidget);
      expect(find.text('Draft'), findsNothing);
      expect(find.text('Unrelated'), findsNothing);
      await tester.pumpWidget(host(revoked: true));
      await tester.pumpAndSettle();
      expect(find.text('Run tests'), findsNothing);
      expect(chart, findsNothing);
    },
  );

  testWidgets('grouped dates identify the shorter last bar and its source', (
    tester,
  ) async {
    final latest = Session.fromJson({
      'id': 'cli-demo',
      'profile': 'lab',
      'source': 'cli',
      'started_at': DateTime(2026, 12, 17, 8).millisecondsSinceEpoch / 1000,
    });
    await tester.pumpWidget(
      host(sessions: [row('Older', -13, 'Atlas', 'dev'), latest]),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('2 days per bar'), findsOneWidget);
    expect(
      find.text('Last bar: 1 day, through snapshot time.'),
      findsOneWidget,
    );
    await tap(tester, find.text('View sessions (1)'));
    expect(find.text('Source: cli'), findsOneWidget);
  });

  testWidgets('token mix only compares paired reports and labels coverage', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        sessions: [...rows, row('Only input', 16, 'Atlas', 'dev', input: 100)],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('200'), findsOneWidget);
    expect(find.text('80% input · 20% output'), findsOneWidget);
    expect(
      find.text('Mix based on 2 of 4 sessions that reported both counts.'),
      findsOneWidget,
    );
    await tester.pumpWidget(
      host(
        sessions: [
          row('Only input', 16, 'Atlas', 'dev', input: 0),
          row('Only output', 15, 'Atlas', 'dev', output: 12),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('token-mix')), findsNothing);
    expect(find.text('0'), findsOneWidget);
  });

  testWidgets('rank only scoped sessions by the selected reported counter', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(400, 1550));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(find.text('Nova'), findsOneWidget);
    expect(find.text('Hidden'), findsNothing);
    expect(
      tester.getTopLeft(find.text('Nova')).dy,
      lessThan(tester.getTopLeft(find.text('Atlas')).dy),
    );
    await tap(tester, find.text('Input'));
    expect(find.text('80 · 80%'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Atlas')).dy,
      lessThan(tester.getTopLeft(find.text('Nova')).dy),
    );
    await tap(tester, find.text('Profiles'));
    expect(find.text('dev'), findsOneWidget);
    await tap(tester, find.text('Output'));
    expect(find.text('5 · 20%'), findsOneWidget);
    expect(find.text('1 of 2 sessions reporting'), findsOneWidget);
    await tap(tester, find.text('lab'));
    expect(find.text('Run tests'), findsOneWidget);
    expect(find.text('Draft'), findsOneWidget);
    expect(find.text('Review build'), findsNothing);
    await tap(tester, find.text('Sources'));
    expect(find.text('Run tests'), findsNothing);
    expect(find.text('Unknown source'), findsOneWidget);
  });

  testWidgets('compact range controls leave room for the activity summary', (
    tester,
  ) async {
    await loadDesignFonts();
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.text('Last 30 days')).dy,
      tester.getCenter(find.text('Last 7 days')).dy,
    );
    await tap(tester, find.text('Last 7 days'));
    expect(find.text('Starts on 2 of 7 days · Peak: 2'), findsOneWidget);
  });

  testWidgets('compact large text can navigate the timeline and ranking', (
    tester,
  ) async {
    await loadDesignFonts();
    await tester.binding.setSurfaceSize(const Size(320, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(host(scale: 2));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Last 30 days'), 170);
    await tap(tester, find.text('Last 30 days'));
    await tester.scrollUntilVisible(find.byTooltip('Previous period'), 170);
    await tap(tester, find.byTooltip('Previous period'));
    expect(find.text('Dec 16, 2026 · 0 starts'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Profiles'), 170);
    await tap(tester, find.text('Profiles'));
    await tester.scrollUntilVisible(find.text('lab'), 170);
    await tap(tester, find.text('lab'));
    expect(find.text('Run tests'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'highlight a disproportionate input share only with full coverage',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1550));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(host());
      await tester.pumpAndSettle();
      const insight =
          'Atlas accounts for 33% of sessions and 80% of input tokens.';
      expect(find.text(insight), findsOneWidget);
      await tap(tester, find.text('Profiles'));
      expect(
        find.text('dev accounts for 33% of sessions and 80% of input tokens.'),
        findsOneWidget,
      );
      await tester.pumpWidget(
        host(sessions: [...rows, row('Missing', 16, 'Atlas', 'dev')]),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('accounts for'), findsNothing);
      expect(find.text('3 of 4 reported input'), findsOneWidget);
      expect(find.text('2 of 4 reported output'), findsOneWidget);
    },
  );
}
