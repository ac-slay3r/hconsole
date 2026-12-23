/// Server-owned history. This projection deliberately retains no raw metadata,
/// tool arguments, output, reasoning, or prompt/transcript text.
final class RecordedSessionActivity {
  const RecordedSessionActivity._(
    this.id,
    this.sequence,
    this.label,
    this.recordedAt,
  );

  final String id;
  final int sequence;
  final String label;
  final DateTime recordedAt;
}

enum ActivityHistoryCoverage {
  complete,
  recordedOnly,
  neverRecorded,
  unavailable,
  unknown,
}

final class SessionActivityHistoryPage {
  const SessionActivityHistoryPage._(
    this.events,
    this.nextCursor,
    this.coverage,
    this.hasGap,
  );

  static const unavailable = SessionActivityHistoryPage._(
    [],
    null,
    ActivityHistoryCoverage.unavailable,
    false,
  );

  final List<RecordedSessionActivity> events;
  final String? nextCursor;
  final ActivityHistoryCoverage coverage;
  final bool hasGap;

  factory SessionActivityHistoryPage.fromJson(Map<String, dynamic> json) {
    final rawEvents = json['events'];
    final more = json['has_more'];
    final cursor = json['next_cursor'];
    final truncated = json['truncated'];
    if (rawEvents is! List ||
        more is! bool ||
        truncated is! bool ||
        (more && (cursor is! String || cursor.isEmpty))) {
      throw const FormatException('Invalid activity history page');
    }
    final coverage = switch (json['coverage']) {
      'complete' => ActivityHistoryCoverage.complete,
      'recorded_only' => ActivityHistoryCoverage.recordedOnly,
      'never_recorded' => ActivityHistoryCoverage.neverRecorded,
      'unavailable' => ActivityHistoryCoverage.unavailable,
      _ => ActivityHistoryCoverage.unknown,
    };
    var gap =
        truncated ||
        coverage == ActivityHistoryCoverage.recordedOnly ||
        coverage == ActivityHistoryCoverage.unknown;
    final events = <RecordedSessionActivity>[];
    for (final raw in rawEvents) {
      if (raw case {
        'id': final String id,
        'seq': final int seq,
        'kind': final String kind,
        'recorded_at': final Object time,
      } when id.isNotEmpty && seq >= 0) {
        final label = switch (kind) {
          'turn.started' => 'Turn started',
          'turn.settled' => 'Turn settled',
          'run.started' => 'Run started',
          'run.settled' => 'Run settled',
          'tool.start' => 'Tool started',
          'tool.complete' => 'Tool ended',
          'subagent.spawn_requested' => 'Subagent requested',
          'subagent.start' => 'Subagent started',
          'subagent.complete' => 'Subagent ended',
          'approval.request' => 'Approval requested',
          'approval.settled' => 'Approval settled',
          _ => null,
        };
        final recordedAt = switch (time) {
          final num seconds
              when seconds.isFinite && seconds.abs() <= 8640000000000 =>
            DateTime.fromMillisecondsSinceEpoch(
              (seconds * 1000).round(),
              isUtc: true,
            ),
          final String iso => DateTime.tryParse(iso),
          _ => null,
        };
        if (label != null && recordedAt != null) {
          final outcome = switch ((kind, raw['metadata'])) {
            ('tool.complete' || 'subagent.complete', {'status': 'success'}) =>
              'Succeeded',
            ('tool.complete' || 'subagent.complete', {'status': 'failed'}) =>
              'Failed',
            ('tool.complete' || 'subagent.complete', {'status': 'cancelled'}) =>
              'Cancelled',
            ('tool.complete' || 'subagent.complete', _) => 'Outcome unknown',
            _ => null,
          };
          events.add(
            RecordedSessionActivity._(
              id,
              seq,
              outcome == null ? label : '$label · $outcome',
              recordedAt,
            ),
          );
          continue;
        }
      }
      gap = true;
    }
    return SessionActivityHistoryPage._(
      List.unmodifiable(events),
      more ? cursor as String : null,
      coverage,
      gap,
    );
  }
}
