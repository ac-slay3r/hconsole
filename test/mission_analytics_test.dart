import 'package:flutter_test/flutter_test.dart';
import 'package:hermes_android/core/models/mission_analytics.dart';
import 'package:hermes_android/core/models/session.dart';

Session _row(
  String id, {
  DateTime? start,
  String? owner,
  int? input,
  int? output,
}) => Session.tryParse({
  'id': id,
  'profile': ?owner,
  'started_at': ?(start == null ? null : start.millisecondsSinceEpoch / 1000),
  'input_tokens': ?input,
  'output_tokens': ?output,
})!;

void main() {
  final loadedAt = DateTime(2026, 12, 17, 12);

  test('workspace only includes rows with a recorded member owner', () {
    final report = MissionAnalytics.fromSessions(
      [
        _row('unknown', input: 100),
        _row('other', owner: 'other', input: 100),
        _row('member', owner: 'infra', input: 0),
        _row('missing', owner: 'infra', output: 5),
      ],
      range: MissionAnalyticsRange.all,
      loadedAt: loadedAt,
      workspaceProfiles: {'infra'},
    );

    expect(report.sessionCount, 2);
    expect(report.inputTokens, 0);
    expect(report.outputTokens, 5);
    expect(report.inputPartial, isTrue);
    expect(report.outputPartial, isTrue);
  });

  test(
    '30-day range clips at snapshot time and counts calendar-day starts',
    () {
      final first = DateTime(2026, 11, 18);
      final report = MissionAnalytics.fromSessions(
        [
          _row('older', start: DateTime(2026, 11, 17, 23, 59), input: 100),
          _row('first', start: first, input: 5),
          _row('same-day', start: DateTime(2026, 11, 18, 14)),
          _row('today', start: loadedAt, input: 2),
          _row('future', start: DateTime(2026, 12, 17, 12, 1), input: 100),
          _row('undated', input: 100),
        ],
        range: MissionAnalyticsRange.last30,
        loadedAt: loadedAt,
      );

      expect(report.sessionCount, 3);
      expect(report.startsByDay, {first: 2, DateTime(2026, 12, 17): 1});
      expect(report.inputTokens, 7);
      expect(report.inputPartial, isTrue);
      expect(report.outputTokens, isNull);
      expect(report.outputPartial, isFalse);
    },
  );

  test('all loaded charts only known starts within the snapshot', () {
    final report = MissionAnalytics.fromSessions(
      [
        _row('late', start: DateTime(2026, 12, 18)),
        _row('a', start: DateTime(2026, 12, 15)),
        _row('missing'),
        _row('b', start: loadedAt),
      ],
      range: MissionAnalyticsRange.all,
      loadedAt: loadedAt,
    );
    expect(report.sessionCount, 4);
    expect(report.startsByDay, {
      DateTime(2026, 12, 15): 1,
      DateTime(2026, 12, 17): 1,
    });
  });

  test(
    'bounded start buckets keep every dated session across years and DST',
    () {
      final included = [
        _row('latest', start: loadedAt),
        _row('spring', start: DateTime(2025, 3, 9, 12)),
        _row('earliest', start: DateTime(2024, 2, 29)),
        _row('fall', start: DateTime(2025, 11, 2, 12)),
      ];
      final report = MissionAnalytics.fromSessions(
        [...included, _row('undated')],
        range: MissionAnalyticsRange.all,
        loadedAt: loadedAt,
      );
      expect(report.uncharted, 1);
      expect(report.periods.length, lessThanOrEqualTo(30));
      expect(report.periods.first.first, DateTime.utc(2024, 2, 29));
      expect(report.periods.last.last, DateTime.utc(2026, 12, 17));
      expect(
        report.periods.expand((p) => p.sessions),
        unorderedEquals(included),
      );
      for (var i = 1; i < report.periods.length; i++) {
        expect(
          report.periods[i].first,
          report.periods[i - 1].last.add(const Duration(days: 1)),
        );
      }
    },
  );
  test(
    'rank missing, explicit zero and real values separately independent of input order',
    () {
      final rows = [
        _row('x', owner: 'a', input: 0),
        _row('y', owner: 'b', input: 5),
        _row('z'),
        _row('q', owner: 'c', input: 5),
      ];
      for (final items in [rows, rows.reversed.toList()]) {
        final groups = AnalyticsGroup.rank(
          items,
          AnalyticsDimension.profiles,
          AnalyticsMetric.input,
        );
        expect(groups.map((g) => g.name), ['b', 'c', 'a', null]);
        expect(groups.map((g) => g.value), [5, 5, 0, null]);
      }
    },
  );
}
