import 'dart:async';

import 'package:flutter/material.dart';

import '../../main.dart';
import '../design/hermes_design.dart'
    show
        HermesDialogAction,
        HermesDialogActionStyle,
        HermesOption,
        showHermesDialog,
        showHermesOptions;
import '../models/agent_profile.dart';
import '../screens/lock_screen.dart';
import '../services/connection_manager.dart';
import '../services/paired_model_admin.dart';
import '../services/paired_server_admin.dart';

/// Key by client, profile name/path and Read-only. The parent owns the
/// validated pairing and closes it when the saved connection changes.
class PairedModelAdminPanel extends StatefulWidget {
  const PairedModelAdminPanel({
    super.key,
    required this.dashboard,
    required this.profile,
    required this.serverLabel,
    required this.readOnly,
    required this.isSelected,
  });

  final DashboardClient dashboard;
  final AgentProfile profile;
  final String serverLabel;
  final bool readOnly;
  final bool Function() isSelected;

  @override
  State<PairedModelAdminPanel> createState() => _PairedModelAdminPanelState();
}

class _PairedModelAdminPanelState extends State<PairedModelAdminPanel> {
  late final PairedModelAdmin _admin;
  ConfiguredModelSnapshot? _snapshot;
  String? _status;
  bool _busy = false;

  bool get _current =>
      mounted && widget.isSelected() && widget.dashboard.hasCurrentAuthority;

  @override
  void initState() {
    super.initState();
    _admin = PairedModelAdmin(
      widget.dashboard,
      widget.profile,
      readOnly: widget.readOnly,
      canProceed: () => _current,
    );
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!_current || _busy) return;
    setState(() {
      _busy = true;
      _snapshot = null;
      _status = null;
    });
    try {
      final snapshot = await _admin.read();
      if (_current) setState(() => _snapshot = snapshot);
    } catch (error) {
      if (_current) setState(() => _status = _failure(error));
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  String _failure(Object error) {
    if (error is ServerAdminUnconfirmed) {
      return 'Could not confirm the model change. Refresh the configured model before trying again.';
    }
    if (error is ModelAdminUnavailable) {
      return 'This Hermes endpoint does not provide a safe configured default-model read.';
    }
    if (error is DashboardAuthException &&
        error.code == DashboardAuthFailureCode.loginRequired) {
      return 'Re-enter and save the Hermes administration sign-in in Edit instance.';
    }
    final code = switch (error) {
      DashboardAuthException(:final statusCode) => statusCode,
      DashboardHttpException(:final statusCode) => statusCode,
      _ => null,
    };
    return switch (code) {
      401 => 'Hermes did not accept the saved sign-in.',
      403 => 'Hermes denied access to this model control.',
      404 || 405 => 'This Hermes endpoint does not expose this model control.',
      412 =>
        'The server profile or model changed. Refresh before trying again.',
      400 || 409 || 422 =>
        'Hermes refused the model change. Refresh the configured model before trying again.',
      _ when error is StateError =>
        'The Hermes target or configuration changed. Refresh before trying again.',
      _ => 'Could not load the configured model from Hermes.',
    };
  }

  String get _target =>
      'Server: ${widget.serverLabel}\n'
      '${widget.dashboard.baseUrl}\nProfile: ${widget.profile.name}';

  Future<bool> _confirm(String title, String message, String button) async {
    if (!_current) return false;
    final accepted = await showHermesDialog<bool>(
      context: context,
      title: title,
      message: message,
      actions: [
        const HermesDialogAction(
          label: 'Cancel',
          value: false,
          style: HermesDialogActionStyle.cancel,
        ),
        HermesDialogAction(
          label: button,
          value: true,
          style: HermesDialogActionStyle.primary,
        ),
      ],
    );
    if (!mounted || !_current || accepted != true) return false;
    final lock = context.findAncestorStateOfType<HermesAppState>()?.appLock;
    if (lock != null &&
        !await LockScreen.verify(context, lock, reason: title)) {
      return false;
    }
    return _current;
  }

  Future<void> _choose() async {
    final snapshot = _snapshot;
    if (!_current ||
        _busy ||
        widget.readOnly ||
        snapshot == null ||
        !snapshot.supportsConditionalChange) {
      return;
    }
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final catalog = await _admin.catalog(snapshot);
      if (!mounted || !_current) return;
      final choices = catalog.providers
          .where(
            (provider) => provider.models.any(
              (model) =>
                  (provider: provider.slug, model: model) != snapshot.model,
            ),
          )
          .toList();
      if (choices.isEmpty) {
        setState(
          () => _status =
              'Hermes reported no other supported, configured models.',
        );
        return;
      }
      final provider = await showHermesOptions<ConfiguredModelProvider>(
        context: context,
        title: 'Configured provider',
        options: [
          for (final provider in choices)
            HermesOption(
              value: provider,
              label: provider.label,
              subtitle: provider.slug,
            ),
        ],
      );
      if (!mounted || !_current || provider == null) return;
      final model = await showHermesOptions<String>(
        context: context,
        title: 'Model on ${provider.label}',
        options: [
          for (final model in provider.models)
            if ((provider: provider.slug, model: model) != snapshot.model)
              HermesOption(value: model, label: model),
        ],
      );
      if (!_current || model == null) return;
      final selection = (provider: provider.slug, model: model);
      final detail =
          '$_target\n\n${_label(snapshot.model)} → ${_label(selection)}';
      final nous = provider.slug.toLowerCase() == 'nous'
          ? '\nHermes may also route unconfigured tools through Nous Tool Gateway.'
          : '';
      if (!await _confirm(
            'Change the default model?',
            '$detail\n\nThis changes the configured default for new chats, not running chats.$nous',
            'Apply',
          ) ||
          !_current) {
        return;
      }
      final observed = await _admin.change(
        catalog,
        selection,
        confirmWarning: (warning) => _confirm(
          'Hermes requires confirmation',
          '$detail\n\n$warning',
          'Confirm model change',
        ),
      );
      if (_current && observed != null) {
        setState(() {
          _snapshot = observed;
          _status = 'Hermes confirmed the default model.';
        });
      }
    } on ModelAdminInspectionOnly catch (error) {
      if (_current) setState(() => _snapshot = error.snapshot);
    } catch (error) {
      if (_current) {
        setState(() {
          _snapshot = null;
          _status = _failure(error);
        });
      }
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  String _label(ConfiguredModel model) => model.model.isEmpty
      ? 'No configured model'
      : model.provider.isEmpty
      ? model.model
      : '${model.provider} / ${model.model}';

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Configured default model'),
        if (snapshot != null) Text(_label(snapshot.model)),
        if (_status != null) Semantics(liveRegion: true, child: Text(_status!)),
        if (snapshot?.supportsConditionalChange == false)
          const Text(
            'Hermes did not provide a validator for changes. This setting is view-only.',
          ),
        if (!widget.readOnly &&
            snapshot?.supportsConditionalChange == true) ...[
          const Text(
            'Opening the list may update the current custom provider’s catalog on Hermes.',
          ),
          TextButton(
            onPressed: _busy ? null : _choose,
            child: const Text('Choose model'),
          ),
        ],
        TextButton(
          onPressed: _busy ? null : _refresh,
          child: const Text('Refresh configured model'),
        ),
      ],
    );
  }
}
