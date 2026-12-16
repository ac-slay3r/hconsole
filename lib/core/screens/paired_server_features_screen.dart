part of 'paired_server_admin_screen.dart';

/// This route borrows the parent's paired administration lease. The parent
/// owns the transport; this route clears its data when that lease is revoked.
class _PairedServerFeatureScreen extends StatefulWidget {
  final PairedServerFeature feature;
  final PairedServerAdmin admin;
  final AgentProfile profile;
  final String server;
  final Listenable pairingWillChange;

  const _PairedServerFeatureScreen({
    required this.feature,
    required this.admin,
    required this.profile,
    required this.server,
    required this.pairingWillChange,
  });

  @override
  State<_PairedServerFeatureScreen> createState() =>
      _PairedServerFeatureScreenState();
}

class _PairedServerFeatureScreenState
    extends State<_PairedServerFeatureScreen> {
  PairedFeatureInventory? _inventory;
  bool _busy = false;
  bool _revoked = false;
  String? _status;

  bool get _ready => mounted && !_revoked && widget.admin.isCurrent;
  bool get _canInspect => widget.feature != PairedServerFeature.mcp;

  @override
  void initState() {
    super.initState();
    widget.pairingWillChange.addListener(_revoke);
    if (!_ready) {
      _revoke();
    } else if (_canInspect) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    widget.pairingWillChange.removeListener(_revoke);
    super.dispose();
  }

  void _revoke() => setState(() {
    _revoked = true;
    _busy = false;
    _inventory = null;
    _status = 'This pairing changed. Reopen Server controls from Instances.';
  });

  Future<void> _load() async {
    if (!_ready || _busy || !_canInspect) return;
    setState(() {
      _busy = true;
      _status = null;
      _inventory = null;
    });
    try {
      final inventory = await widget.admin.items(
        widget.feature,
        widget.profile,
        canDispatch: () => _ready && ModalRoute.of(context)?.isCurrent == true,
      );
      if (_ready) setState(() => _inventory = inventory);
    } catch (error) {
      if (_ready) {
        setState(() => _status = _failure(error));
      }
    } finally {
      if (_ready) setState(() => _busy = false);
    }
  }

  String _failure(Object error) {
    if (error is DashboardAuthException ||
        error is DashboardHttpException &&
            (error.statusCode == 401 || error.statusCode == 403)) {
      return _PairedServerAdminScreenState._failure(error);
    }
    if (error is StateError) {
      return 'The selected profile is no longer available. Reopen Server controls to choose a profile.';
    }
    if (widget.feature == PairedServerFeature.cron &&
        error is DashboardHttpException &&
        (error.statusCode == 404 || error.statusCode == 405)) {
      return 'This Hermes endpoint does not expose a verified inventory for '
          'the selected profile. hconsole did not try the older jobs endpoint.';
    }
    return 'Inventory is unavailable for this profile on this Hermes endpoint.';
  }

  Widget _row(PairedFeatureItem item) => switch (item) {
    PairedSkill() => ListTile(
      title: Text(item.name),
      subtitle: item.id == item.name ? null : Text(item.id),
    ),

    PairedScheduledJob() => ListTile(
      title: Text(item.name),
      subtitle: Text(
        [
          item.stateLabel ?? 'Unknown state',
          if (item.enabled case final bool enabled)
            enabled ? 'Enabled' : 'Disabled',
          if (item.scheduleLabel case final String label) label,
          if (item.nextRunAt case final String timestamp)
            'Next run: $timestamp',
        ].join(' · '),
      ),
    ),
  };

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: HermesAppBar(title: Text(widget.feature.title)),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Server: ${widget.server}'),
          Text('Profile: ${widget.profile.name}'),
          if (widget.feature == PairedServerFeature.cron)
            const Text(
              'Scheduled jobs are view-only. Pause, resume, and run now are '
              'unavailable because hconsole has no verified write for this profile.',
            )
          else
            Text(widget.feature.description),
          if (widget.admin.readOnly)
            const Text('Read-only is on for this device.'),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null)
            Semantics(liveRegion: true, child: Text(_status!)),
          if (_inventory?.complete == false)
            Semantics(
              liveRegion: true,
              child: const Text(
                'Hermes reported a partial inventory. Some entries may be missing.',
              ),
            ),
          if (_inventory case (
            items: final items,
            complete: final complete,
          )) ...[
            if (complete && items.isEmpty)
              const Text('Hermes reported no entries.'),
            for (final item in items) _row(item),
          ],
          if (!_revoked && _canInspect)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy ? null : _load,
                child: const Text('Refresh from Hermes'),
              ),
            ),
        ],
      ),
    ),
  );
}
