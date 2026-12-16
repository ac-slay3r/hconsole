import 'dart:async';

import 'package:http/http.dart' as http;

import '../models/agent_profile.dart';
import 'connection_manager.dart';
import 'paired_server_admin.dart';

typedef ConfiguredModel = ({String provider, String model});
typedef _Principal = ({String user, String provider});
typedef _Configured = ({ConfiguredModel pair, String? revision});

final class ConfiguredModelSnapshot {
  const ConfiguredModelSnapshot._(
    this._owner,
    this._principal,
    this._configured,
  );
  final PairedModelAdmin _owner;
  final _Principal _principal;
  final _Configured _configured;
  ConfiguredModel get model => _configured.pair;
  bool get supportsConditionalChange => _configured.revision != null;
}

/// The versioned endpoint did not return a usable configured model.
final class ModelAdminUnavailable implements Exception {
  const ModelAdminUnavailable._();
}

/// The versioned endpoint still supports inspection but no longer supplies a
/// validator for changes.
final class ModelAdminInspectionOnly implements Exception {
  const ModelAdminInspectionOnly._(this.snapshot);
  final ConfiguredModelSnapshot snapshot;
}

final class ConfiguredModelProvider {
  const ConfiguredModelProvider._(this.slug, this.label, this.models);
  final String slug;
  final String label;
  final List<String> models;
}

final class ConfiguredModelCatalog {
  const ConfiguredModelCatalog._(this._snapshot, this.providers);
  final ConfiguredModelSnapshot _snapshot;
  final List<ConfiguredModelProvider> providers;
}

/// Only the selected profile's configured main model. The caller supplies the
/// same revocable Dashboard client used to validate the saved admin pairing.
final class PairedModelAdmin {
  PairedModelAdmin(
    this._dashboard,
    this._profile, {
    required this.readOnly,
    required this.canProceed,
  });

  final DashboardClient _dashboard;
  final AgentProfile _profile;
  final bool readOnly;
  final bool Function() canProceed;
  static const _versionedRoute = 'admin/v1/model/default';
  static final _profileName = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
  static final _unsafeText = RegExp(
    r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]',
  );
  bool _changing = false;

  void _checkCurrent() {
    if (!_dashboard.hasCurrentAuthority || !canProceed()) {
      throw StateError('The selected administration target changed');
    }
    final name = _profile.name;
    if (!_profileName.hasMatch(name) ||
        name == 'current' ||
        _profile.path.trim().isEmpty) {
      throw StateError('Select a named Hermes profile');
    }
  }

  Future<Map<String, dynamic>> _get(String route) async {
    _checkCurrent();
    final result = await _dashboard.apiGet(route, retried: true);
    _checkCurrent();
    return result;
  }

  String _scoped(String route, {bool catalog = false}) =>
      '$route?${Uri(queryParameters: {'profile': _profile.name, if (catalog) 'explicit_only': 'true'}).query}';

  Future<_Principal> _principal() async {
    final identity = await _get('auth/me');
    final user = identity['user_id'];
    final provider = identity['provider'];
    if (user is! String ||
        user.trim().isEmpty ||
        provider is! String ||
        provider.trim().isEmpty) {
      throw const FormatException('Hermes did not confirm an identity');
    }
    return (user: user, provider: provider);
  }

  Future<void> _verifyProfile() async {
    final roster = (await _get('profiles'))['profiles'];
    final matches = roster is List
        ? roster.whereType<Map>().where((row) => row['name'] == _profile.name)
        : const <Map>[];
    if (matches.singleOrNull?['path'] != _profile.path) {
      throw StateError('The selected Hermes profile is no longer available');
    }
  }

  static final _strongValidator = RegExp(r'^"[\x21\x23-\x7e]{1,256}"$');

  static ConfiguredModel? _pair(Object? main) {
    if (main
        case {'provider': final String provider, 'model': final String model}
        when (provider.isEmpty || _token(provider, 256)) &&
            (model.isEmpty || _token(model, 512))) {
      return (provider: provider, model: model);
    }
    return null;
  }

  Future<_Configured?> _versionedConfigured() async {
    try {
      final main = (await _get(_scoped(_versionedRoute)))['main'];
      final pair = _pair(main);
      final revision = main is Map ? main['revision'] : null;
      if (pair != null) {
        return (
          pair: pair,
          revision:
              revision is String &&
                  _strongValidator.stringMatch(revision) == revision
              ? revision
              : null,
        );
      }
    } on DashboardHttpException catch (error) {
      // Preserve sign-in failures, denials and rejected redirects.
      final status = error.statusCode;
      if (status != 404 && status != 405 && (status < 500 || status >= 600)) {
        rethrow;
      }
    } on FormatException {
      // Some older mounts serve an HTML document for unrecognized GETs.
    } on TimeoutException {
      // No verified configured model was received.
    } on http.ClientException {
      // No verified configured model was received.
    }
    // Legacy inspection can initialize configuration even on GET.
    return null;
  }

  Future<ConfiguredModelSnapshot> read() async {
    final principal = await _principal();
    await _verifyProfile();
    final model = await _versionedConfigured();
    if (model == null) throw const ModelAdminUnavailable._();
    return _verifiedSnapshot(principal, model);
  }

  Future<ConfiguredModelSnapshot> _verifiedSnapshot(
    _Principal principal,
    _Configured model,
  ) async {
    await _verifyProfile();
    await _verifyAuthority(principal);
    return ConfiguredModelSnapshot._(this, principal, model);
  }

  Future<void> _verifyAuthority(_Principal principal) async {
    if (await _principal() != principal) {
      throw StateError('The Hermes sign-in changed');
    }
  }

  Future<void> _verifySnapshot(ConfiguredModelSnapshot snapshot) async {
    if (readOnly) throw StateError('Device Read-only is on');
    if (!snapshot.supportsConditionalChange) {
      throw StateError('Hermes does not support conditional model changes');
    }
    if (!identical(snapshot._owner, this)) {
      throw StateError(
        'This selection belongs to another administration target',
      );
    }
    await _verifyAuthority(snapshot._principal);
    await _verifyProfile();
    final current = await _versionedConfigured();
    if (current == null) throw const ModelAdminUnavailable._();
    if (current.revision == null) {
      throw ModelAdminInspectionOnly._(
        await _verifiedSnapshot(snapshot._principal, current),
      );
    }
    if (current != snapshot._configured) {
      throw StateError('The configured default model changed');
    }
    // The target might have changed while the versioned read was in flight.
    await _verifyProfile();
    await _verifyAuthority(snapshot._principal);
  }

  static bool _token(Object? value, int max) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= max &&
      value == value.trim() &&
      !_unsafeText.hasMatch(value);

  Future<ConfiguredModelCatalog> catalog(
    ConfiguredModelSnapshot snapshot,
  ) async {
    await _verifySnapshot(snapshot);
    // Never request unconfigured providers or force discovery. The pinned
    // Hermes picker can still cache discovery for the *current* custom provider.
    final raw = (await _get(
      _scoped('model/options', catalog: true),
    ))['providers'];
    if (raw is! List) {
      throw const FormatException('Invalid Hermes model catalog');
    }
    final providers = <ConfiguredModelProvider>[];
    final rows = raw.whereType<Map>().toList();
    final slugCounts = <String, int>{};
    for (final row in rows) {
      final slug = row['slug'];
      if (slug is String) {
        slugCounts.update(slug.toLowerCase(), (n) => n + 1, ifAbsent: () => 1);
      }
    }
    for (final row in rows) {
      final slug = row['slug'];
      final ids = row['models'];
      if (slug is! String ||
          !_token(slug, 256) ||
          slugCounts[slug.toLowerCase()] != 1 ||
          row['authenticated'] != true ||
          ids is! List ||
          row['source'] == 'local-runtime' ||
          const {
            'auto',
            'custom',
            'local',
            'moa',
          }.contains(slug.toLowerCase())) {
        continue;
      }
      final models = ids
          .whereType<String>()
          .where((id) => _token(id, 512))
          .toSet()
          .toList();
      if (models.isEmpty) continue;
      final label = row['name'];
      providers.add(
        ConfiguredModelProvider._(
          slug,
          label is String && _token(label, 256) ? label : slug,
          List.unmodifiable(models),
        ),
      );
    }
    await _verifyAuthority(snapshot._principal);
    return ConfiguredModelCatalog._(snapshot, List.unmodifiable(providers));
  }

  /// [confirmWarning] must obtain fresh consent to the server's exact warning.
  /// Re-validate the same target and previous configuration after both dialogs.
  /// Returns null on cancellation, not a successful change.
  Future<ConfiguredModelSnapshot?> change(
    ConfiguredModelCatalog catalog,
    ConfiguredModel selection, {
    required Future<bool> Function(String warning) confirmWarning,
  }) async {
    if (_changing) throw StateError('A model change is already in progress');
    _changing = true;
    try {
      final before = catalog._snapshot;
      if (selection == before.model ||
          !catalog.providers.any(
            (row) =>
                row.slug == selection.provider &&
                row.models.contains(selection.model),
          )) {
        throw StateError('Select a different configured model from Hermes');
      }
      var reply = await _post(before, selection, confirmed: false);
      if (reply['confirm_required'] == true) {
        final message = reply['confirm_message'];
        if (reply['ok'] != false ||
            !_echoes(reply, selection) ||
            message is! String ||
            message.trim().isEmpty ||
            message.length > 4096) {
          throw const ServerAdminUnconfirmed();
        }
        if (!await confirmWarning(message)) return null;
        reply = await _post(before, selection, confirmed: true);
      }
      if (reply['ok'] != true ||
          (reply.containsKey('confirm_required') &&
              reply['confirm_required'] != false) ||
          !_echoes(reply, selection)) {
        throw const ServerAdminUnconfirmed();
      }
      try {
        await _verifyAuthority(before._principal);
        await _verifyProfile();
        final after = await _versionedConfigured();
        await _verifyProfile();
        await _verifyAuthority(before._principal);
        if (after != null &&
            after.revision != null &&
            after.pair == selection &&
            after.revision != before._configured.revision) {
          return ConfiguredModelSnapshot._(this, before._principal, after);
        }
      } catch (_) {
        throw const ServerAdminUnconfirmed();
      }
      throw const ServerAdminUnconfirmed();
    } finally {
      _changing = false;
    }
  }

  bool _echoes(Map<String, dynamic> reply, ConfiguredModel selection) =>
      reply['scope'] == 'main' &&
      reply['provider'] == selection.provider &&
      reply['model'] == selection.model;

  Future<Map<String, dynamic>> _post(
    ConfiguredModelSnapshot before,
    ConfiguredModel selection, {
    required bool confirmed,
  }) async {
    await _verifySnapshot(before);
    _checkCurrent();
    try {
      final response = await _dashboard.apiPost(
        _scoped(_versionedRoute),
        ifMatch: before._configured.revision!,
        body: {
          'scope': 'main',
          'provider': selection.provider,
          'model': selection.model,
          'accept_no_pricing': confirmed,
        },
        retried: true, // Never replay a model mutation, even after a 401.
      );
      _checkCurrent();
      return response;
    } on DashboardHttpException catch (error) {
      if (const {
        400,
        401,
        403,
        404,
        405,
        409,
        412,
        422,
      }.contains(error.statusCode)) {
        rethrow;
      }
      throw const ServerAdminUnconfirmed();
    } catch (_) {
      throw const ServerAdminUnconfirmed();
    }
  }
}
