import 'dart:async';

import 'package:flutter/material.dart';

import '../models/agent_profile.dart';
import '../services/connection_manager.dart';
import '../services/paired_profile_admin.dart';
import '../widgets/hermes_app_bar.dart';

/// Open from Server controls with its resolved pairing and strict client.
/// The caller retains ownership of the client and of the pairing change listener.
final class PairedProfileAdminScreen extends StatefulWidget {
  const PairedProfileAdminScreen({
    required this.connection,
    required this.dashboard,
    required this.pairingChanges,
    super.key,
  });

  final SavedConnection connection;
  final DashboardClient dashboard;
  final Listenable pairingChanges;

  @override
  State<PairedProfileAdminScreen> createState() =>
      _PairedProfileAdminScreenState();
}

class _PairedProfileAdminScreenState extends State<PairedProfileAdminScreen> {
  late final _admin = PairedProfileAdmin(widget.dashboard);
  final _soulText = TextEditingController();
  ProfileSoulSnapshot? _soul;
  List<AgentProfile>? _profiles;
  String? _status;
  bool _busy = false;
  bool _invalidated = false;

  bool get _ready =>
      mounted && !_invalidated && widget.dashboard.hasCurrentAuthority;
  bool get _blocked => _busy || !_ready;

  @override
  void initState() {
    super.initState();
    widget.pairingChanges.addListener(_invalidate);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    widget.pairingChanges.removeListener(_invalidate);
    _soulText.dispose();
    super.dispose();
  }

  void _clearSoul() {
    _soul = null;
    _soulText.clear();
  }

  void _invalidate() => setState(() {
    _invalidated = true;
    _profiles = null;
    _clearSoul();
    _busy = false;
    _status = 'This pairing changed. Reopen Server controls from Instances.';
  });

  Future<void> _refresh() async {
    if (_blocked) return;
    setState(() {
      _busy = true;
      _clearSoul();
      _status = null;
    });
    try {
      final roster = await _admin.profiles();
      if (_ready) setState(() => _profiles = roster);
    } catch (error) {
      if (_ready) {
        setState(() {
          _profiles = null;
          _status = _failure(error);
        });
      }
    } finally {
      if (_ready) setState(() => _busy = false);
    }
  }

  Future<void> _openSoul(AgentProfile profile) async {
    if (_blocked || _profiles == null) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final observed = await _admin.readSoul(profile);
      if (_ready) {
        setState(() {
          _soul = observed;
          _soulText.text = observed.content;
        });
      }
    } catch (error) {
      if (_ready) setState(() => _status = _failure(error));
    } finally {
      if (_ready) setState(() => _busy = false);
    }
  }

  String _failure(Object error) {
    if (error is DashboardAuthException &&
        error.code == DashboardAuthFailureCode.loginRequired) {
      return 'Re-enter and save the Hermes administration sign-in in Edit instance.';
    }
    final code = switch (error) {
      DashboardHttpException(:final statusCode) => statusCode,
      DashboardAuthException(:final statusCode) => statusCode,
      _ => null,
    };
    return switch (code) {
      401 =>
        'Hermes did not accept the saved sign-in. Check it in Edit instance.',
      403 => 'Hermes denied access to profiles.',
      404 ||
      405 => 'This Hermes endpoint does not expose this profile control.',
      _ => 'Could not load profiles from Hermes.',
    };
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: HermesAppBar(title: const Text('Manage profiles')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            widget.connection.label,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          SelectableText(widget.dashboard.baseUrl),
          if (widget.connection.readOnly)
            const Text('Read-only is on for this device.'),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null)
            Semantics(liveRegion: true, child: Text(_status!)),
          if (_soul == null && _profiles != null) ..._buildRoster(_profiles!),
          if (_soul case final snapshot?) ...[
            Text('Profile: ${snapshot.profile.name}'),
            const Text(
              'SOUL.md is view-only here. Hermes cannot make sure a save '
              'still targets the same profile and document.',
            ),
            if (!snapshot.exists)
              const Text('This profile has no SOUL.md yet.'),
            TextField(
              controller: _soulText,
              readOnly: true,
              keyboardType: TextInputType.multiline,
              minLines: 4,
              maxLines: 8,
              decoration: const InputDecoration(labelText: 'SOUL.md'),
            ),
            TextButton(
              onPressed: _blocked
                  ? null
                  : () => setState(() {
                      _clearSoul();
                      _status = null;
                    }),
              child: const Text('Back to profiles'),
            ),
          ],
          if (!_invalidated)
            TextButton(
              onPressed: _blocked ? null : _refresh,
              child: const Text('Refresh from Hermes'),
            ),
        ],
      ),
    ),
  );

  List<Widget> _buildRoster(List<AgentProfile> profiles) => [
    const Text(
      'Creating profiles is unavailable here because the supported Hermes '
      'creation route also creates a shell command on the server.',
    ),
    if (profiles.isEmpty)
      const Text('Hermes did not report any manageable profiles.'),
    if (profiles.isNotEmpty)
      const Text('Select a profile to open its SOUL.md.'),
    for (final profile in profiles)
      ListTile(
        title: Text(profile.name),
        subtitle: profile.displayName.isEmpty
            ? null
            : Text(profile.displayName),
        trailing: const Icon(Icons.chevron_right),
        onTap: _blocked ? null : () => _openSoul(profile),
      ),
  ];
}
