import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/hermes_design.dart'
    show HermesOption, HermesSelectRow, showHermesOptions;
import '../models/agent_profile.dart';
import '../services/connection_manager.dart';
import '../services/paired_server_admin.dart';
import '../utils/transport_privacy.dart';
import '../widgets/hermes_app_bar.dart';
import '../widgets/paired_model_admin_panel.dart';
import 'paired_profile_admin_screen.dart';

part 'paired_server_features_screen.dart';

class PairedServerAdminScreen extends StatefulWidget {
  final String connectionId;
  final ConnectionManager connManager;
  final DashboardClient Function(SavedConnection)? createClient;

  const PairedServerAdminScreen({
    required this.connectionId,
    required this.connManager,
    this.createClient,
    super.key,
  });

  @override
  State<PairedServerAdminScreen> createState() =>
      _PairedServerAdminScreenState();
}

class _PairedServerAdminScreenState extends State<PairedServerAdminScreen> {
  late final Listenable _changes;
  SavedConnection? _connection;
  DashboardClient? _client;
  Uri? _webappUri;
  PairedServerAdmin? _admin;
  List<AgentProfile> _profiles = [];
  AgentProfile? _profile;
  String? _status;
  bool _busy = true;
  bool _invalidated = false;

  @override
  void initState() {
    super.initState();
    _changes = widget.connManager.connectionWillChangeFor(widget.connectionId)
      ..addListener(_invalidate);
    unawaited(_openPairing());
  }

  Future<void> _openPairing() async {
    try {
      final connection = await widget.connManager
          .currentConnectionForAdministration(widget.connectionId);
      if (!_ready) return;
      _connection = connection;
      if (connection == null) {
        _status = 'This pairing is no longer saved.';
        return;
      }
      if (connection.dashboardUrl?.trim().isNotEmpty != true) {
        _status =
            'This pairing is chat-only. Edit this instance to add its Hermes administration URL and sign-in.';
        return;
      }
      final client = _client =
          (widget.createClient ?? DashboardClient.pairedAdministration)(
            connection,
          );
      _admin = PairedServerAdmin(client, readOnly: connection.readOnly);
      _webappUri = _savedBrowserUri(connection);
    } on Exception {
      if (_ready) {
        _status = 'Could not open the saved Hermes administration connection.';
      }
    } on StateError {
      if (_ready) {
        _status =
            'This pairing changed. Reopen Server controls from Instances.';
      }
    } on ArgumentError {
      if (_ready) {
        _status =
            'Use an HTTPS or private-network administration URL in Edit instance.';
      }
    } finally {
      if (_ready) setState(() => _busy = false);
    }
    if (_admin != null && _ready) await _refresh();
  }

  static Uri? _savedBrowserUri(SavedConnection connection) {
    // The browser does not use the native client's emulator address rewrite.
    // If its saved URL is ineligible, omit only the browser shortcut.
    final raw = connection.dashboardUrl?.trim() ?? '';
    if (raw.isEmpty || raw.contains('\\')) return null;
    final explicit = raw.contains('://') ? raw : 'http://$raw';
    final authority = RegExp(
      r'^https?://([^/?#]+)',
      caseSensitive: false,
    ).firstMatch(explicit)?.group(1);
    if (authority == null) return null;
    // Require a literal host and optional decimal port before Uri can
    // normalize away empty userinfo or accept alternate integer syntax.
    final hostPort = RegExp(
      r'^(?:\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9._-]+)(?::([0-9]{1,5}))?$',
    ).firstMatch(authority);
    if (hostPort == null || hostPort.end != authority.length) return null;
    if (hostPort.group(1) case final port?) {
      final number = int.parse(port);
      if (number < 1 || number > 65535) return null;
    }
    final uri = connection.dashboardUri;
    if (uri == null ||
        !const {'https', 'http'}.contains(uri.scheme) ||
        uri.authority.contains('@') ||
        uri.hasQuery ||
        uri.hasFragment ||
        TransportPrivacy.classify(uri.toString()) ==
            TransportPrivacyClass.publicCleartext) {
      return null;
    }
    return uri;
  }

  void _invalidate() {
    _client?.close();
    setState(() {
      _invalidated = true;
      _busy = false;
      _profiles = [];
      _profile = null;
      _webappUri = null;
      _status = 'This pairing changed. Reopen Server controls from Instances.';
    });
  }

  @override
  void dispose() {
    _changes.removeListener(_invalidate);
    _client?.close();
    super.dispose();
  }

  bool get _ready => mounted && !_invalidated;

  static String _failure(Object error) {
    if (error is DashboardAuthException &&
        error.code == DashboardAuthFailureCode.loginRequired) {
      return 'Re-enter and save the Hermes administration sign-in in Edit instance to authorize this URL.';
    }
    final statusCode = switch (error) {
      DashboardHttpException(:final statusCode) => statusCode,
      DashboardAuthException(:final statusCode) => statusCode,
      _ => null,
    };
    if (statusCode == 401) {
      return 'Hermes did not accept the saved sign-in. Check it in Edit instance.';
    }
    if (statusCode == 403) {
      return 'Hermes denied access to these controls.';
    }
    if (statusCode == 404 || statusCode == 405) {
      return 'This Hermes endpoint does not expose these controls.';
    }
    return 'Could not load server controls. Check the connection and try again.';
  }

  Future<void> _refresh({AgentProfile? selection}) async {
    final admin = _admin;
    if (admin == null || !_ready || _busy) return;
    final target = selection ?? _profile;
    setState(() {
      _busy = true;
      _status = null;
      // Retire the previous panel's lease at selection, not after the new
      // roster arrives. Its in-flight model probe must not revive that panel.
      if (selection != null) _profile = null;
    });
    try {
      final roster = await admin.profiles();
      if (!_ready) return;
      final profile = roster
          .where((p) => p.name == target?.name && p.path == target?.path)
          .singleOrNull;
      setState(() {
        _profiles = roster;
        _profile = profile;
        if (roster.isEmpty) {
          _status = 'Hermes did not report any manageable profiles.';
        }
      });
    } catch (error) {
      if (_ready) setState(() => _status = _failure(error));
    } finally {
      if (_ready) setState(() => _busy = false);
    }
  }

  Future<void> _selectProfile() async {
    final profile = await showHermesOptions<AgentProfile>(
      context: context,
      title: 'Server profile',
      selected: _profile,
      options: [
        for (final p in _profiles) HermesOption(value: p, label: p.name),
      ],
    );
    if (_ready && profile != null && profile != _profile) {
      await _refresh(selection: profile);
    }
  }

  Future<void> _manageProfiles() async {
    final connection = _connection;
    final client = _client;
    if (!_ready || _busy || connection == null || client == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => PairedProfileAdminScreen(
          connection: connection,
          dashboard: client,
          pairingChanges: _changes,
        ),
      ),
    );
    if (_ready) await _refresh();
  }

  Future<void> _openWebapp() async {
    final uri = _webappUri;
    if (!_ready ||
        _busy ||
        uri == null ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } on Exception {
      // Use the same local error for unsupported or failed browser launches.
    }
    if (mounted && !_invalidated && ModalRoute.of(context)?.isCurrent == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not open the Hermes Webapp in your browser.'),
        ),
      );
    }
  }

  void _openFeature(PairedServerFeature feature) {
    final admin = _admin;
    final profile = _profile;
    if (!_ready || _busy || admin == null || profile == null) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _PairedServerFeatureScreen(
          feature: feature,
          admin: admin,
          profile: profile,
          server: _connection!.label,
          pairingWillChange: _changes,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: HermesAppBar(title: const Text('Server controls')),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(
            _connection?.label ?? 'Hermes',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          if (_client != null) SelectableText(_client!.baseUrl),
          if (_connection?.readOnly == true)
            const Text('Read-only is on for this device.'),

          if (_profiles.isNotEmpty)
            HermesSelectRow(
              title: 'Server profile',
              value: _profile?.name ?? 'Select a profile',
              onTap: _busy ? null : _selectProfile,
            ),
          if (_client != null && !_invalidated)
            ListTile(
              title: const Text('Manage profiles'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy ? null : _manageProfiles,
            ),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null)
            Semantics(liveRegion: true, child: Text(_status!)),
          if (_profile != null)
            for (final feature in PairedServerFeature.values)
              ListTile(
                title: Text(feature.title),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy ? null : () => _openFeature(feature),
              ),
          if ((_client, _connection, _profile) case (
            final DashboardClient client,
            final SavedConnection connection,
            final AgentProfile profile,
          ))
            PairedModelAdminPanel(
              key: ValueKey((
                client,
                profile.name,
                profile.path,
                connection.readOnly,
              )),
              dashboard: client,
              profile: profile,
              serverLabel: connection.label,
              readOnly: connection.readOnly,
              isSelected: () =>
                  _ready &&
                  ModalRoute.of(context)?.isActive != false &&
                  identical(_client, client) &&
                  _profile?.name == profile.name &&
                  _profile?.path == profile.path,
            ),
          if (_profile != null) ...[
            const Text('Server toolsets'),
            const Text(
              'Toolset inspection is unavailable. Reading this setting can '
              'create files on the Hermes server, so hconsole does not request it here.',
            ),
          ],
          if (_admin != null && !_invalidated)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _busy ? null : _refresh,
                child: const Text('Refresh from Hermes'),
              ),
            ),
          if (_webappUri != null)
            ListTile(
              title: const Text('Open Hermes Webapp'),
              subtitle: const Text(
                'Opens in your browser. hconsole does not send your sign-in.',
              ),
              trailing: const Icon(Icons.open_in_new),
              onTap: _busy ? null : _openWebapp,
            ),
        ],
      ),
    ),
  );
}
