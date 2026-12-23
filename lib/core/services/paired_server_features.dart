part of 'paired_server_admin.dart';

enum PairedServerFeature {
  skills('Skills', 'Profile-local skills are view-only here.'),
  mcp(
    'MCP servers',
    'MCP inspection is unavailable. Reading this list can create files on '
        'the Hermes server, so hconsole does not request it here.',
  ),
  cron(
    'Scheduled jobs',
    'Saved schedules are view-only here. Jobs cannot be run from this screen.',
  );

  final String title;
  final String description;
  const PairedServerFeature(this.title, this.description);
}

sealed class PairedFeatureItem {
  String get name;
}

final class PairedSkill implements PairedFeatureItem {
  final String id;
  @override
  final String name;

  const PairedSkill._(this.id, this.name);
}

final class PairedScheduledJob implements PairedFeatureItem {
  final String id;
  final bool? enabled;
  final String? stateLabel;
  final String? scheduleLabel;
  final String? nextRunAt;

  const PairedScheduledJob._(
    this.id,
    this.enabled,
    this.stateLabel,
    this.scheduleLabel,
    this.nextRunAt,
  );

  @override
  String get name => id;
}

typedef PairedFeatureInventory = ({
  List<PairedFeatureItem> items,
  bool complete,
});

extension PairedServerFeatures on PairedServerAdmin {
  static final _skillId = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$');
  static final _jobId = RegExp(r'^[0-9a-f]{12}$');
  static final _timestamp = RegExp(
    r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})?$',
  );

  bool get isCurrent => _dashboard.hasCurrentAuthority;

  Future<PairedFeatureInventory> items(
    PairedServerFeature feature,
    AgentProfile profile, {
    required bool Function() canDispatch,
  }) async {
    if (feature == PairedServerFeature.mcp) {
      throw UnsupportedError('No verified read-only MCP inventory');
    }
    await _principal();
    if (!canDispatch()) {
      throw StateError('Inventory request was cancelled');
    }
    // This roster check fences path changes in the client. Hermes enforces
    // the owner grant and exact, currently enrolled incarnation on the GET.
    await _verifyTarget(profile);

    final (endpoint, key) = feature == PairedServerFeature.skills
        ? ('skills', 'skills')
        : ('scheduled-jobs', 'jobs');
    final result = await _dashboard.apiGet(
      'admin/v1/inventory/$endpoint?${_query(profile)}',
      // Do not reauthenticate and replay a denied inventory request.
      retried: true,
      canDispatch: canDispatch,
    );
    final complete = result['complete'];
    final rows = result[key];
    if (result['profile'] != profile.name ||
        complete is! bool ||
        rows is! List ||
        rows.length > 256) {
      throw const FormatException('Invalid Hermes inventory response');
    }
    final ids = <String>{};
    return (
      complete: complete,
      items: List<PairedFeatureItem>.unmodifiable(
        rows.map((row) {
          if (row case {'id': final String id} when ids.add(id)) {
            return feature == PairedServerFeature.skills
                ? _skill(row)
                : _scheduledJob(row);
          }
          throw const FormatException('Invalid or duplicate inventory ID');
        }),
      ),
    );
  }

  PairedSkill _skill(Object? row) {
    if (row case {
      'id': final String id,
      'name': final String name,
    } when _skillId.hasMatch(id) && _skillId.hasMatch(name)) {
      return PairedSkill._(id, name);
    }
    throw const FormatException('Invalid Hermes skill metadata');
  }

  PairedScheduledJob _scheduledJob(Object? row) {
    if (row
        case {
          'id': final String id,
          'enabled': final bool? enabled,
          'state': final String? state,
          'schedule_kind': final String? kind,
          'next_run_at': final String? nextRunAt,
        }
        when _jobId.hasMatch(id) &&
            (nextRunAt == null || _timestamp.hasMatch(nextRunAt))) {
      return PairedScheduledJob._(
        id,
        enabled,
        switch (state) {
          'scheduled' => 'Scheduled',
          'paused' => 'Paused',
          'completed' => 'Completed',
          'running' => 'Running',
          'error' => 'Error',
          null => null,
          _ => throw const FormatException('Invalid Hermes job state'),
        },
        switch (kind) {
          'once' => 'One-time',
          'interval' => 'Interval',
          'cron' => 'Cron',
          null => null,
          _ => throw const FormatException('Invalid Hermes schedule kind'),
        },
        nextRunAt,
      );
    }
    throw const FormatException('Invalid Hermes scheduled job metadata');
  }
}
