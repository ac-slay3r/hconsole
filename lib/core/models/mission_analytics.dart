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
  final int inputCount;
  final int outputCount;
  bool get inputPartial => inputCount > 0 && inputCount < sessionCount;
  bool get outputPartial => outputCount > 0 && outputCount < sessionCount;
  final Map<DateTime, int> startsByDay;
  final List<StartPeriod> periods;
  final List<Session> rows;
  final int pairedCount;
  final double? inputShare;
  int get uncharted =>
      sessionCount - startsByDay.values.fold(0, (a, b) => a + b);

  const MissionAnalytics._({
    required this.sessionCount,
    required this.inputTokens,
    required this.outputTokens,
    required this.inputCount,
    required this.outputCount,
    required this.startsByDay,
    required this.periods,
    required this.rows,
    required this.pairedCount,
    required this.inputShare,
  });

  /// Compare like-for-like rows. Skip missing names, incomplete counters
  /// and differences smaller than five percentage points.
  ({String name, double sessions, double tokens, AnalyticsMetric metric})?
  concentration(List<AnalyticsGroup> groups, AnalyticsMetric selected) {
    ({String name, double sessions, double tokens, AnalyticsMetric metric})?
    best;
    for (final metric in [AnalyticsMetric.input, AnalyticsMetric.output]) {
      if (selected != AnalyticsMetric.sessions && selected != metric) continue;
      final input = metric == AnalyticsMetric.input;
      if (input ? inputPartial : outputPartial) continue;
      final total = input ? inputTokens : outputTokens;
      if (total == null || total <= 0) continue;
      for (final group in groups) {
        final name = group.name;
        if (name == null) continue;
        final sessions = group.rows.length / sessionCount;
        final tokens =
            group.rows.fold<int>(0, (n, row) => n + metric.value(row)!) / total;
        final gap = tokens - sessions;
        if (gap >= 0.05 &&
            (best == null || gap > best.tokens - best.sessions)) {
          best = (
            name: name,
            sessions: sessions,
            tokens: tokens,
            metric: metric,
          );
        }
      }
    }
    return best;
  }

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
    var pairedCount = 0;
    var pairedInput = 0;
    var pairedOutput = 0;
    var inputCount = 0;
    var outputCount = 0;
    var inputTokens = 0;
    var outputTokens = 0;
    final starts = <DateTime, List<Session>>{};
    final rows = <Session>[];
    for (final session in sessions) {
      // Avoid assigning an unowned legacy row to a workspace heuristically.
      if (workspaceProfiles != null &&
          !workspaceProfiles.contains(session.profile?.trim())) {
        continue;
      }
      final start = session.startedAt;
      final dated = start.isFinite && start > 0 && start <= endSeconds;
      if (startSeconds != null && (!dated || start < startSeconds)) continue;
      if (dated) {
        final date = DateTime.fromMillisecondsSinceEpoch(
          (start * 1000).floor(),
        );
        final day = DateTime(date.year, date.month, date.day);
        (starts[day] ??= []).add(session);
      }
      rows.add(session);
      sessionCount++;
      final sample = MissionUsageSample.fromSession(session);
      if ((sample.inputTokens, sample.outputTokens) case (
        final i?,
        final o?,
      ) when i >= 0 && o >= 0) {
        pairedCount++;
        pairedInput += i;
        pairedOutput += o;
      }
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
      pairedCount: pairedCount,
      inputShare: pairedInput + pairedOutput > 0
          ? pairedInput / (pairedInput + pairedOutput)
          : null,
      inputTokens: inputCount > 0 ? inputTokens : null,
      outputTokens: outputCount > 0 ? outputTokens : null,
      inputCount: inputCount,
      outputCount: outputCount,
      startsByDay: Map.unmodifiable(
        starts.map((k, v) => MapEntry(k, v.length)),
      ),
      periods: StartPeriod.timeline(starts, through, days),
      rows: List.unmodifiable(rows),
    );
  }
}

/// Adjacent calendar intervals. Limit the overview even with very old starts.
final class StartPeriod {
  const StartPeriod(this.first, this.last, this.sessions);
  final DateTime first;
  final DateTime last;
  final List<Session> sessions;

  static List<StartPeriod> timeline(
    Map<DateTime, List<Session>> byDay,
    DateTime through,
    int? days,
  ) {
    if (byDay.isEmpty) return const [];
    // UTC here is a serial for local date labels, not a timezone conversion.
    DateTime serial(DateTime d) => DateTime.utc(d.year, d.month, d.day);
    final end = serial(through);
    final dates = byDay.keys.toList()..sort();
    final length = days ?? end.difference(serial(dates.first)).inDays + 1;
    final width = (length / 30).ceil();
    final start = end.subtract(Duration(days: length - 1));
    final buckets = List.generate((length / width).ceil(), (_) => <Session>[]);
    for (final date in dates) {
      buckets[serial(date).difference(start).inDays ~/ width].addAll(
        byDay[date]!,
      );
    }
    return List.unmodifiable([
      for (var i = 0; i < buckets.length; i++)
        StartPeriod(
          start.add(Duration(days: i * width)),
          i == buckets.length - 1
              ? end
              : start.add(Duration(days: (i + 1) * width - 1)),
          List.unmodifiable(buckets[i]),
        ),
    ]);
  }
}

enum AnalyticsDimension {
  models('Models', 'Default / unspecified'),
  profiles('Profiles', 'Unknown profile'),
  sources('Sources', 'Unknown source');

  const AnalyticsDimension(this.label, this.missing);
  final String label;
  final String missing;
  String? key(Session row) {
    final text = switch (this) {
      models => row.model,
      profiles => row.profile ?? '',
      sources => row.source,
    }.trim();
    return text.isEmpty || (this == models && text == 'Default') ? null : text;
  }
}

enum AnalyticsMetric {
  sessions('Sessions'),
  input('Input'),
  output('Output');

  const AnalyticsMetric(this.label);
  final String label;
  int? value(Session row) {
    final sample = MissionUsageSample.fromSession(row);
    final v = switch (this) {
      sessions => 1,
      input => sample.inputTokens,
      output => sample.outputTokens,
    };
    return v != null && v >= 0 ? v : null;
  }
}

final class AnalyticsGroup {
  const AnalyticsGroup._(this.name, this.rows, this.value, this.reporting);
  final String? name;
  final List<Session> rows;
  final int? value;
  final int reporting;

  static List<AnalyticsGroup> rank(
    List<Session> rows,
    AnalyticsDimension dimension,
    AnalyticsMetric metric,
  ) {
    final groups = <String?, List<Session>>{};
    for (final row in rows) {
      (groups[dimension.key(row)] ??= []).add(row);
    }
    final result = <AnalyticsGroup>[];
    for (final entry in groups.entries) {
      final values = entry.value.map(metric.value).whereType<int>().toList();
      result.add(
        AnalyticsGroup._(
          entry.key,
          List.unmodifiable(entry.value),
          values.isEmpty ? null : values.reduce((a, b) => a + b),
          values.length,
        ),
      );
    }
    return result..sort((a, b) {
      final byValue = (b.value ?? -1).compareTo(a.value ?? -1);
      return byValue != 0 ? byValue : (a.name ?? '').compareTo(b.name ?? '');
    });
  }
}
