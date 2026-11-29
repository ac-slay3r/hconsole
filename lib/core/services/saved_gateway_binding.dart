import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/connection.dart';
import '../utils/transport_privacy.dart';

/// Non-secret coordination between the saved Gateway writer and run poller.
/// A pending marker is committed before changing metadata or Keystore. A
/// failed/interrupted write leaves the marker pending rather than authorizing
/// a potentially mixed endpoint/key pair.
class SavedGatewayBinding {
  static const connectionsKey = 'saved_connections';
  static const pending = 'pending';

  static String key(String id) => 'saved_gateway_binding_v1.$id';

  static String? canonicalBase(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        TransportPrivacy.classify(uri.toString()) ==
            TransportPrivacyClass.publicCleartext) {
      return null;
    }
    // Keep path case; only strip the slash used to join the API path.
    return uri.toString().replaceFirst(RegExp(r'/+$'), '');
  }

  static String? readRevision(SharedPreferences prefs, String id) =>
      prefs.getString(key(id));

  static String? boundBase(String revision) {
    final separator = revision.indexOf('\n');
    return separator < 1 ? null : revision.substring(separator + 1);
  }

  static Future<void> markPending(SharedPreferences prefs, String id) =>
      _store(prefs, id, pending);

  static Future<void> publish(
    SharedPreferences prefs,
    String id,
    String revision,
    String? base,
  ) => _store(prefs, id, '$revision\n${base ?? ''}');

  static Future<void> _store(
    SharedPreferences prefs,
    String id,
    String state,
  ) async {
    if (!await prefs.setString(key(id), state)) {
      throw StateError('Could not persist saved Gateway binding');
    }
  }

  /// Reload local prefs before certifying an endpoint, since the listener and
  /// editor run in different Flutter engines. Never hydrate saved secrets here.
  static Future<({String? base, String? revision})> readCurrent(
    String id,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return (base: currentBase(prefs, id), revision: readRevision(prefs, id));
  }

  static String? currentBase(SharedPreferences prefs, String id) {
    String? base;
    if (id.isNotEmpty) {
      for (final raw
          in prefs.getStringList(connectionsKey) ?? const <String>[]) {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        if (map['id'] != id) continue;
        if (base != null || (map['api_key'] as String?)?.isNotEmpty == true) {
          return null;
        }
        base = canonicalBase(SavedConnection.fromMap(map).gatewayUrl);
        if (base == null) return null;
      }
    }
    return base;
  }
}
