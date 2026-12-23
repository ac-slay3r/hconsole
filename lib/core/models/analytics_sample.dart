import '../utils/chat_turn.dart' show effectiveUserDisplayKind;
import '../utils/session_timestamp.dart';
import 'session.dart';

typedef AnalyticsGet =
    Future<Map<String, dynamic>> Function(
      String endpoint,
      bool Function() valid,
    );
typedef ReplyPoint = ({double end, double seconds});

/// Optional, screen-lifetime projection. No transcript text, arguments or results.
final class AnalyticsSample {
  final int attempted;
  final int verified;
  final Map<String, int> tools;
  final List<ReplyPoint> replies;
  final List<double> failures;
  const AnalyticsSample._(
    this.attempted,
    this.verified,
    this.tools,
    this.replies,
    this.failures,
  );

  static bool eligible(Session row) {
    final profile = row.profile;
    return profile != null &&
        profile != 'all' &&
        profile != '.' &&
        profile != '..' &&
        RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$').hasMatch(profile) &&
        RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._:-]{0,255}$').hasMatch(row.id);
  }

  static Future<AnalyticsSample?> load(
    Iterable<Session> rows,
    DateTime snapshot,
    AnalyticsGet get,
    bool Function() valid,
  ) async {
    final end = snapshot.millisecondsSinceEpoch / 1000;
    final eligibleRows =
        rows
            .where((r) => eligible(r) && r.startedAt > 0 && r.startedAt <= end)
            .toList()
          ..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    final targets = eligibleRows.take(6).toList();
    final tools = <String, int>{};
    final replies = <ReplyPoint>[];
    final failures = <double>[];
    var verified = 0;
    for (final row in targets) {
      if (!valid()) return null;
      final path =
          'sessions/${Uri.encodeComponent(row.id)}/messages?profile=${Uri.encodeQueryComponent(row.profile!)}&limit=100&order=latest&offset=0&inline_images=false&tool_preview_chars=1';
      late final Map<String, dynamic> page;
      try {
        page = await get(path, valid);
      } on Exception {
        continue;
      } on StateError {
        continue;
      }
      if (!valid()) return null;
      final messages = page['messages'];
      if (page['profile'] != row.profile ||
          page['session_id'] != row.id ||
          messages is! List ||
          messages.length > 100 ||
          messages.any(
            (m) =>
                m is! Map || m['session_id'] is! String || m['role'] is! String,
          )) {
        continue;
      }
      verified++;
      double? start;
      for (final m in messages.cast<Map>()) {
        final at = normalizeEpochTimestamp(m['timestamp']);
        if (m['session_id'] != row.id ||
            at == null ||
            at < row.startedAt ||
            at > end) {
          start = null;
          continue;
        }
        final kind = m['display_kind'];
        if (kind == 'failed_turn' ||
            (m['role'] == 'assistant' && m['finish_reason'] == 'error')) {
          failures.add(at);
          start = null;
          continue;
        }
        if (kind != null && kind != '') {
          if (kind == 'steer' && m['role'] == 'user') {
            final content = m['content'];
            if (content is String && content.trim().isNotEmpty) start = at;
          }
          continue;
        }
        if (m['role'] == 'tool') {
          final name = m['tool_name'];
          if (name is String &&
              RegExp(r'^[a-zA-Z0-9_./:-]{1,128}$').hasMatch(name)) {
            tools[name] = (tools[name] ?? 0) + 1;
          }
        } else if (m['role'] == 'user') {
          // Older REST histories also encode runtime notices as untyped users.
          if (effectiveUserDisplayKind(m.cast<String, dynamic>()).isEmpty) {
            start = at;
          }
        } else if (m['role'] == 'assistant' && start != null) {
          final calls = m['tool_calls'];
          if (calls != null &&
              calls != '' &&
              calls != '[]' &&
              !(calls is List && calls.isEmpty)) {
            continue;
          }
          final content = m['content'];
          if (content is! String ||
              content.trim().isEmpty ||
              m['finish_reason'] == 'tool_calls') {
            continue;
          }
          if (at >= start) replies.add((end: at, seconds: at - start));
          start = null;
        }
      }
    }
    replies.sort((a, b) => a.end.compareTo(b.end));
    return valid()
        ? AnalyticsSample._(
            targets.length,
            verified,
            Map.unmodifiable(tools),
            List.unmodifiable(replies),
            List.unmodifiable(failures),
          )
        : null;
  }
}
