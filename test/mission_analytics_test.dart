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
}
