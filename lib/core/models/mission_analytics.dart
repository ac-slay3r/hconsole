import 'mission_control.dart';
import 'session.dart';

enum MissionAnalyticsRange {
  all(null),
  last7(7),
  last30(30);

  const MissionAnalyticsRange(this.days);
  final int? days;
}

/// A projection of the session rows already visible in Mission Control.
/// Token counters are session totals, not measurements at the start date.
final class MissionAnalytics {
  final int sessionCount;
  final int? inputTokens;
  final int? outputTokens;
  final bool inputPartial;
  final bool outputPartial;
  final Map<DateTime, int> startsByDay;

  const MissionAnalytics._({
    required this.sessionCount,
    required this.inputTokens,
    required this.outputTokens,
    required this.inputPartial,
    required this.outputPartial,
    required this.startsByDay,
  });

  factory MissionAnalytics.fromSessions(
    Iterable<Session> sessions, {
    required MissionAnalyticsRange range,
    required DateTime loadedAt,
    Set<String>? workspaceProfiles,
  }) {
    final through = loadedAt.toLocal();
    final endSeconds = through.millisecondsSinceEpoch / 1000;
    final days = range.days;
    // Calendar boundaries, not fixed 24-hour steps across DST.
    final startSeconds = days == null
        ? null
        : DateTime(
                through.year,
                through.month,
                through.day - days + 1,
              ).millisecondsSinceEpoch /
              1000;
    var sessionCount = 0;
    var inputCount = 0;
    var outputCount = 0;
    var inputTokens = 0;
    var outputTokens = 0;
    final starts = <DateTime, int>{};
    for (final session in sessions) {
      // Avoid assigning an unowned legacy row to a workspace heuristically.
      if (workspaceProfiles != null &&
          !workspaceProfiles.contains(session.profile?.trim())) {
        continue;
      }
      if (startSeconds != null) {
        final start = session.startedAt;
        if (!start.isFinite ||
            start <= 0 ||
            start < startSeconds ||
            start > endSeconds) {
          continue;
        }
        final date = DateTime.fromMillisecondsSinceEpoch(
          (start * 1000).floor(),
        );
        final day = DateTime(date.year, date.month, date.day);
        starts.update(day, (count) => count + 1, ifAbsent: () => 1);
      }
      sessionCount++;
      final sample = MissionUsageSample.fromSession(session);
      if (sample.inputTokens case final value? when value >= 0) {
        inputCount++;
        inputTokens += value;
      }
      if (sample.outputTokens case final value? when value >= 0) {
        outputCount++;
        outputTokens += value;
      }
    }
    return MissionAnalytics._(
      sessionCount: sessionCount,
      inputTokens: inputCount > 0 ? inputTokens : null,
      outputTokens: outputCount > 0 ? outputTokens : null,
      inputPartial: inputCount > 0 && inputCount < sessionCount,
      outputPartial: outputCount > 0 && outputCount < sessionCount,
      startsByDay: Map.unmodifiable(starts),
    );
  }
}
