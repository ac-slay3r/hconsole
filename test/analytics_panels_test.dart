import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/analytics_sample.dart';
import 'package:hermes_android/core/models/session.dart';
import 'mission_analytics_screen_test.dart' show host, tap;
import 'support/design_shots.dart';

Session sample(
  String id, {
  int day = 17,
  int hour = 10,
  String owner = 'dev',
  Map<String, dynamic> data = const {},
}) => Session.fromJson({
  'id': id,
  'title': id,
  'profile': owner,
  'model': 'Test model',
  'started_at': DateTime(2026, 12, day, hour).millisecondsSinceEpoch / 1000,
  ...data,
});
void main() {
  setUpAll(loadDesignFonts);
  Future<void> open(
    WidgetTester t,
    String tab, {
    List<Session>? rows,
    double scale = 1,
  }) async {
    await t.binding.setSurfaceSize(const Size(390, 1450));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(host(sessions: rows, scale: scale));
    await t.pumpAndSettle();
    await tap(t, find.text(tab));
  }

  testWidgets(
    'heatmap drills into local weekday and time without excluded profiles',
    (t) async {
      await open(t, 'Heatmap');
      expect(find.text('Thu · 08:00–11:59 · 2 starts'), findsOneWidget);
      await tap(t, find.byKey(const ValueKey('heat-2-8')));
      expect(find.text('Tue · 08:00–11:59 · 1 start'), findsOneWidget);
      await tap(t, find.text('View sessions (1)'));
      expect(find.text('Draft'), findsOneWidget);
      expect(find.text('Unrelated'), findsNothing);
      await tap(t, find.byKey(const ValueKey('heat-1-0')));
      expect(find.text('Mon · 00:00–03:59 · 0 starts'), findsOneWidget);
      expect(find.text('Draft'), findsNothing);
    },
  );

  testWidgets(
    'agent graph links only scoped same-profile parents and distinguishes branches',
    (t) async {
      await open(
        t,
        'Agents',
        rows: [
          sample(
            'other-child',
            owner: 'lab',
            data: {'parent_session_id': 'root', 'source': 'subagent'},
          ),
          sample(
            'child',
            data: {'parent_session_id': 'root', 'source': 'subagent'},
          ),
          sample(
            'branch',
            data: {'parent_session_id': 'root', 'source': 'cli'},
          ),
          sample('root'),
          sample(
            'private',
            owner: 'other',
            data: {'parent_session_id': 'root'},
          ),
        ],
      );
      expect(find.text('root'), findsOneWidget);
      await tap(t, find.text('root'));
      expect(find.text('Delegated · child'), findsOneWidget);
      expect(find.text('Linked · branch'), findsOneWidget);
      expect(find.textContaining('other-child'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      await tap(t, find.text('Delegated · child'));
      expect(find.text('Source: subagent'), findsOneWidget);
      await tap(t, find.text('lab · 1'));
      expect(find.text('other-child'), findsOneWidget);
      expect(find.text('root'), findsNothing);
    },
  );

  testWidgets(
    'costs never substitute estimates or treat a missing day as free',
    (t) async {
      await open(
        t,
        'Costs',
        rows: [
          sample(
            'a',
            day: 14,
            data: {'estimated_cost_usd': 99, 'actual_cost_usd': 2.5},
          ),
          sample('b', data: {'actual_cost_usd': 0}),
          sample('c', data: {'estimated_cost_usd': 0.75}),
          sample('x', owner: 'other', data: {'actual_cost_usd': 9}),
        ],
      );
      expect(find.text(r'Actual · $2.50'), findsOneWidget);
      expect(find.text('2 of 3 sessions reporting'), findsOneWidget);
      await tap(t, find.byKey(const ValueKey('cost-3')));
      expect(find.text(r'Dec 17, 2026 · $0.00 · 1/2 reported'), findsOneWidget);
      await tap(t, find.text('Estimated'));
      expect(find.text(r'Estimated · $99.75'), findsOneWidget);
      await tap(t, find.byKey(const ValueKey('cost-1')));
      expect(find.text('Dec 15, 2026 · No starts'), findsOneWidget);
    },
  );

  testWidgets('cache reuse is token weighted and only uses complete reports', (
    t,
  ) async {
    await open(
      t,
      'Cache',
      rows: [
        sample(
          'a',
          data: {
            'input_tokens': 40,
            'cache_read_tokens': 60,
            'cache_write_tokens': 0,
          },
        ),
        sample(
          'b',
          data: {
            'input_tokens': 90,
            'cache_read_tokens': 0,
            'cache_write_tokens': 10,
          },
        ),
        sample('missing', data: {'input_tokens': 10, 'cache_read_tokens': 700}),
      ],
    );
    expect(find.text('30% of prompt tokens reused'), findsOneWidget);
    expect(find.text('2 of 3 sessions with all three counts'), findsOneWidget);
    await tap(t, find.text('View sessions (2)'));
    expect(find.text('missing'), findsNothing);
    expect(find.text('Cache read: 60 · Write: 0'), findsOneWidget);
  });

  testWidgets(
    'tool volume preserves zero, ignores absent counts and ranks models',
    (t) async {
      await open(
        t,
        'Tools',
        rows: [
          sample('a', data: {'tool_call_count': 6}),
          sample('b', data: {'tool_call_count': 0}).copyWith(title: 'b'),
          sample('missing'),
        ],
      );
      expect(find.text('6 tool calls'), findsOneWidget);
      expect(find.text('2 of 3 sessions reporting'), findsOneWidget);
      expect(find.text('Test model'), findsOneWidget);
    },
  );

  testWidgets('performance never substitutes session lifetime for reply time', (
    t,
  ) async {
    await open(
      t,
      'Performance',
      rows: [
        sample('a', data: {'end_reason': 'error'}),
        sample('b', data: {'end_reason': 'normal'}),
        sample('open'),
      ],
    );
    expect(find.text('1 error closure · 2 reported reasons'), findsOneWidget);
    expect(
      find.text('Reply times require scoped history access.'),
      findsOneWidget,
    );
  });

  test('legacy runtime notices do not reset the human reply timer', () async {
    final row = sample('s');
    Map<String, dynamic> at(int seconds, String role, String content) => {
      'session_id': row.id,
      'timestamp': row.startedAt + seconds,
      'role': role,
      'content': content,
    };
    final result = await AnalyticsSample.load(
      [row],
      DateTime(2026, 12, 17, 11),
      (_, _) async => {
        'session_id': row.id,
        'profile': row.profile,
        'messages': [
          at(0, 'user', 'Start'),
          at(9, 'user', '[Continuing toward your standing goal]\nGoal: finish'),
          at(11, 'user', '[System: active model changed]'),
          at(15, 'assistant', 'Done'),
          at(16, 'user', 'Next'),
          at(
            18,
            'user',
            'What does [Continuing toward your standing goal] mean?',
          ),
          at(20, 'assistant', 'Explanation'),
        ],
      },
      () => true,
    );
    expect(result!.replies.map((point) => point.seconds), [15.0, 2.0]);
  });

  test('performance times replies from the last nonempty user steer', () async {
    final row = sample('s');
    Map<String, dynamic> message(
      int seconds,
      String role,
      String content, {
      String? kind,
    }) => {
      'session_id': row.id,
      'timestamp': row.startedAt + seconds,
      'role': role,
      'content': content,
      'display_kind': ?kind,
    };

    final result = await AnalyticsSample.load(
      [row],
      DateTime(2026, 12, 17, 11),
      (_, _) async => {
        'session_id': row.id,
        'profile': row.profile,
        'messages': [
          message(0, 'user', 'Start'),
          message(12, 'user', 'Change direction', kind: 'steer'),
          message(13, 'user', 'Internal notice', kind: 'internal_notification'),
          message(14, 'user', '   ', kind: 'steer'),
          message(15, 'assistant', 'Done'),
        ],
      },
      () => true,
    );
    expect(result!.replies.single.seconds, 3.0);
  });

  testWidgets(
    'history analysis is opt-in, scoped and drops foreign tool and text data',
    (t) async {
      final calls = <String>[];
      final start = DateTime(2026, 12, 17, 10).millisecondsSinceEpoch / 1000;
      await t.binding.setSurfaceSize(const Size(390, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        host(
          sessions: [
            sample('s'),
            sample('foreign', owner: 'other'),
            sample('wrong'),
            sample('missing', owner: ''),
            sample('..'),
          ],
          history: (path, valid) async {
            expect(valid(), isTrue);
            calls.add(path);
            return {
              'session_id': path.contains('/wrong/') ? 'wrong' : 's',
              'profile': path.contains('/wrong/') ? 'other' : 'dev',
              'messages': [
                {
                  'role': 'user',
                  'session_id': 's',
                  'timestamp': start,
                  'content': 'do not show',
                },
                {
                  'role': 'assistant',
                  'session_id': 's',
                  'timestamp': start + 1,
                  'tool_calls': [
                    {
                      'function': {'name': 'search'},
                    },
                  ],
                },
                {
                  'role': 'tool',
                  'session_id': 's',
                  'timestamp': start + 2,
                  'tool_name': 'search',
                  'content': 'never display this',
                },
                {
                  'role': 'assistant',
                  'session_id': 's',
                  'timestamp': start + 5,
                  'content': 'private reply',
                },
                {'role': 'user', 'session_id': 's', 'timestamp': start + 7},
                {
                  'role': 'assistant',
                  'session_id': 's',
                  'timestamp': start + 11,
                  'display_kind': 'failed_turn',
                },
                {
                  'role': 'tool',
                  'session_id': 'z',
                  'timestamp': start + 13,
                  'tool_name': 'foreign_tool',
                },
              ],
            };
          },
        ),
      );
      await t.pumpAndSettle();
      await tap(t, find.text('Tools'));
      expect(calls, isEmpty);
      await tap(t, find.text('Analyze recent history'));
      expect(calls, hasLength(2));
      expect(
        calls,
        contains(
          'sessions/s/messages?profile=dev&limit=100&order=latest&offset=0&inline_images=false&tool_preview_chars=1',
        ),
      );
      expect(find.text('search'), findsOneWidget);
      expect(find.text('foreign_tool'), findsNothing);
      expect(find.textContaining('never display'), findsNothing);
      expect(find.text('1 of 2 sampled sessions verified'), findsOneWidget);
      await tap(t, find.text('Performance'));
      expect(find.text('Median reply · 5.0 s'), findsOneWidget);
      expect(find.text('1 recorded failure'), findsOneWidget);
      expect(find.textContaining('private reply'), findsNothing);
      expect(calls, hasLength(2));
      await tap(t, find.text('Last 7 days'));
      expect(find.text('Median reply · 5.0 s'), findsNothing);
      expect(calls, hasLength(2));
    },
  );

  testWidgets(
    'smaller resample resets navigation and failures are timestamped',
    (t) async {
      await t.binding.setSurfaceSize(const Size(390, 1450));
      addTearDown(() => t.binding.setSurfaceSize(null));
      var pass = 0;
      final at = DateTime(2026, 12, 17, 10).millisecondsSinceEpoch / 1000;
      await t.pumpWidget(
        host(
          sessions: [sample('item')],
          history: (path, valid) async {
            pass++;
            return {
              'session_id': 'item',
              'profile': 'dev',
              'messages': [
                for (var i = 0; i < (pass == 1 ? 4 : 1); i++) ...[
                  {
                    'session_id': 'item',
                    'role': 'user',
                    'timestamp': at + i * 10,
                  },
                  {
                    'session_id': 'item',
                    'role': 'assistant',
                    'timestamp': at + i * 10 + 2,
                    'content': 'ok',
                  },
                ],
                {
                  'session_id': 'item',
                  'role': 'assistant',
                  'timestamp': at + 60,
                  'display_kind': 'failed_turn',
                },
              ],
            };
          },
        ),
      );
      await t.pumpAndSettle();
      await tap(t, find.text('Performance'));
      await tap(t, find.text('Analyze recent history'));
      await tap(t, find.byKey(const ValueKey('reply-2')));
      await tap(t, find.text('Resample history'));
      expect(t.takeException(), isNull);
      expect(
        find.text('Latest 1 of 1 timed replies · oldest first'),
        findsOneWidget,
      );
      expect(find.text('Last failure · Dec 17, 10:01:00'), findsOneWidget);
    },
  );

  testWidgets(
    'cost view discloses shorter last interval even for an all-loaded range',
    (t) async {
      await open(
        t,
        'Costs',
        rows: [
          sample('new', data: {'actual_cost_usd': 0.003}),
          sample('old', day: -13, data: {'actual_cost_usd': 0.001}),
        ],
      );
      expect(
        find.textContaining('2 days per bar · Last bar: 1 day'),
        findsOneWidget,
      );
      expect(find.text(r'Actual · <$0.01'), findsOneWidget);
    },
  );

  testWidgets(
    'all panels fit large text on a compact handset and resize in place',
    (t) async {
      await t.binding.setSurfaceSize(const Size(320, 640));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        host(
          scale: 2,
          sessions: [
            sample(
              'root',
              data: {
                'actual_cost_usd': 0.3,
                'tool_call_count': 2,
                'end_reason': 'timeout',
                'input_tokens': 14,
                'cache_read_tokens': 80,
                'cache_write_tokens': 2,
              },
            ),
          ],
        ),
      );
      await t.pumpAndSettle();
      for (final entry in {
        'Heatmap': 'When sessions start',
        'Agents': 'Agent relationships',
        'Cache': 'Cache efficiency',
        'Costs': 'Session costs',
        'Tools': 'Tool usage',
        'Performance': 'Reply times & failures',
      }.entries) {
        await t.scrollUntilVisible(find.text(entry.key), 120);
        await tap(t, find.text(entry.key));
        await t.scrollUntilVisible(find.text(entry.value), 120);
        expect(t.takeException(), isNull);
        await t.binding.setSurfaceSize(const Size(720, 800));
        await t.pumpAndSettle();
        expect(find.text(entry.value), findsOneWidget);
        await t.binding.setSurfaceSize(const Size(320, 640));
        await t.pumpAndSettle();
        await t.drag(find.byType(ListView).first, const Offset(0, 2500));
        await t.pumpAndSettle();
      }
    },
  );
}
