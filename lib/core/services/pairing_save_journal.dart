import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/capability_matrix.dart';
import '../models/connection.dart';
import 'secure_storage.dart';

/// An immutable local pairing intent. Null credential fields mean no change.
/// The entire record, including credentials, is written to secure storage only.
class PairingSave {
  final SavedConnection connection;
  final String? dashboardToken;
  final String? dashboardUsername;
  final String? dashboardPassword;
  final String? bridgeUrl;
  final String? bridgeToken;
  final CapabilityMatrix? capabilities;
  final bool activate;

  const PairingSave({
    required this.connection,
    this.dashboardToken,
    this.dashboardUsername,
    this.dashboardPassword,
    this.bridgeUrl,
    this.bridgeToken,
    this.capabilities,
    required this.activate,
  });

  Map<String, Object?> _encode() => {
    'version': 1,
    'connection': connection.toMap(),
    'gateway_key': connection.apiKey,
    'dashboard_token': dashboardToken,
    'dashboard_username': dashboardUsername,
    'dashboard_password': dashboardPassword,
    'bridge_url': bridgeUrl,
    'bridge_token': bridgeToken,
    'capabilities': capabilities?.toJson(),
    'activate': activate,
  };

  factory PairingSave._decode(Map<String, dynamic> json) {
    if (json['version'] != 1) {
      throw const FormatException('Pairing journal version');
    }
    final connection = SavedConnection.fromMap(
      json['connection'] as Map<String, dynamic>,
    );
    if (connection.id.isEmpty) {
      throw const FormatException('Pairing journal ID');
    }
    return PairingSave(
      connection: connection.copyWith(apiKey: json['gateway_key'] as String),
      dashboardToken: json['dashboard_token'] as String?,
      dashboardUsername: json['dashboard_username'] as String?,
      dashboardPassword: json['dashboard_password'] as String?,
      bridgeUrl: json['bridge_url'] as String?,
      bridgeToken: json['bridge_token'] as String?,
      capabilities: switch (json['capabilities']) {
        final Map<String, dynamic> json => CapabilityMatrix.fromJson(json),
        _ => null,
      },
      activate: json['activate'] as bool,
    );
  }
}

/// Binds an explicitly supplied credential to the exact saved Dashboard URL.
/// Read only from secure storage. Legacy credentials without this proof are
/// not eligible for the dedicated native administration client.
String? dashboardCredentialScope(
  SavedConnection conn, {
  String? token,
  String? username,
  String? password,
}) {
  final endpoint = conn.dashboardUrl?.trim();
  if (endpoint == null || endpoint.isEmpty) return null;
  final credential = switch (conn.dashboardAuthMode) {
    AuthMode.sessionToken when token != null && token.trim().isNotEmpty => [
      token,
    ],
    AuthMode.basicAuth || AuthMode.cookieSession
        when username != null &&
            username.trim().isNotEmpty &&
            password != null &&
            password.isNotEmpty =>
      [username, password],
    _ => null,
  };
  if (credential == null) return null;
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            endpoint,
            conn.dashboardAuthMode.storageKey,
            ...credential,
          ]),
        ),
      )
      .toString();
}

/// Roll-forward log for local pairing. Acknowledged and read-back writes are
/// replayable; this is not a cross-store transaction or a power-loss guarantee.
class PairingSaveJournal {
  static const markerKey = 'pending_pairing_id_v1';
  final SharedPreferences prefs;
  final SecureStorage secure;
  final String connectionsKey;
  final String activeKey;

  const PairingSaveJournal(
    this.prefs,
    this.secure, {
    required this.connectionsKey,
    required this.activeKey,
  });

  Future<PairingSave?> read() async {
    final id = prefs.getString(markerKey);
    if (id == null) return null;
    final raw = await secure.readPairingJournal();
    if (raw == null) {
      // Interrupted before staging or after all material writes completed.
      try {
        await _writePrefs(prefs.remove(markerKey));
      } catch (_) {
        // A stale discovery hint alone never represents an active save.
      }
      return null;
    }
    try {
      final save = PairingSave._decode(jsonDecode(raw) as Map<String, dynamic>);
      if (save.connection.id != id) throw const FormatException();
      return save;
    } catch (_) {
      // JSON errors can include source text. The source contains credentials.
      throw const FormatException('Cannot decode the pending pairing save');
    }
  }

  Future<void> stage(PairingSave save) async {
    final id = save.connection.id;
    if (id.isEmpty) throw ArgumentError('Missing pairing ID');
    // Publish non-secret discovery before writing the secure journal. Startup
    // can then skip an unnecessary Keystore read when no save was interrupted.
    await _writePrefs(prefs.setString(markerKey, id));
    if (prefs.getString(markerKey) != id) {
      throw StateError('Pairing marker write was not confirmed');
    }
    final raw = jsonEncode(save._encode());
    await secure.writePairingJournal(raw);
    if (await secure.readPairingJournal() != raw) {
      throw StateError('Pairing journal write was not confirmed');
    }
  }

  Future<void> replay(
    PairingSave save, {
    Future<void> Function()? beforeCleanup,
  }) async {
    final conn = save.connection;
    final id = conn.id;
    if (conn.apiKey.isNotEmpty) {
      await _ensure(
        conn.apiKey,
        () => secure.readApiKey(id),
        (value) => secure.writeApiKey(id, value),
      );
    }
    for (final (field, value) in [
      ('token', save.dashboardToken),
      ('user', save.dashboardUsername),
      ('pass', save.dashboardPassword),
    ]) {
      if (value == null) continue;
      await _ensure(
        value,
        () => secure.readDashboardSecret(id, field),
        (value) => secure.writeDashboardSecret(id, field, value),
      );
    }
    final dashboardScope = dashboardCredentialScope(
      conn,
      token: save.dashboardToken,
      username: save.dashboardUsername,
      password: save.dashboardPassword,
    );
    if (dashboardScope != null) {
      await _ensure(
        dashboardScope,
        () => secure.readDashboardSecret(id, 'scopev1'),
        (value) => secure.writeDashboardSecret(id, 'scopev1', value),
      );
    }
    for (final (field, value) in [
      ('url', save.bridgeUrl),
      ('token', save.bridgeToken),
    ]) {
      if (value == null) continue;
      await _ensure(
        value,
        () => secure.readBridge(id, field),
        (value) => secure.writeBridge(id, field, value),
      );
    }

    await prefs.reload();
    final caps = save.capabilities;
    if (caps != null) {
      final key = 'capabilities_$id';
      final value = jsonEncode(caps.toJson());
      if (prefs.getString(key) != value) {
        await _writePrefs(prefs.setString(key, value));
        if (prefs.getString(key) != value) {
          throw StateError('Pairing capabilities write was not confirmed');
        }
      }
    }
    final metadata = jsonEncode(conn.toMap());
    final rows = prefs.getStringList(connectionsKey) ?? <String>[];
    final index = rows.indexWhere(
      (row) => (jsonDecode(row) as Map<String, dynamic>)['id'] == id,
    );
    if (index < 0 || rows[index] != metadata) {
      if (index < 0) {
        rows.insert(0, metadata);
      } else {
        rows[index] = metadata;
      }
      await _writePrefs(prefs.setStringList(connectionsKey, rows));
      if (!(prefs.getStringList(connectionsKey) ?? const []).contains(
        metadata,
      )) {
        throw StateError('Pairing metadata write was not confirmed');
      }
    }
    if (save.activate && prefs.getString(activeKey) != id) {
      await _writePrefs(prefs.setString(activeKey, id));
      if (prefs.getString(activeKey) != id) {
        throw StateError('Pairing selection write was not confirmed');
      }
    }
    await beforeCleanup?.call();
    await secure.deletePairingJournal();
    if (await secure.readPairingJournal() != null) {
      throw StateError('Pairing journal cleanup was not confirmed');
    }
    await _writePrefs(prefs.remove(markerKey));
    if (prefs.containsKey(markerKey)) {
      throw StateError('Pairing marker cleanup was not confirmed');
    }
  }

  Future<void> _writePrefs(Future<bool> write) async {
    try {
      if (!await write) throw StateError('Pairing preferences rejected write');
    } finally {
      // SharedPreferences changes its Dart cache even on a rejected write.
      await prefs.reload();
    }
  }

  static Future<void> _ensure(
    String expected,
    Future<String?> Function() read,
    Future<void> Function(String) write,
  ) async {
    if (await read() == expected) return;
    await write(expected);
    if (await read() != expected) {
      throw StateError('Pairing credential write was not confirmed');
    }
  }
}
