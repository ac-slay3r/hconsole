import '../models/connection.dart';
import 'package:flutter/foundation.dart';

/// A remote instance pairing URI with Gateway access and, optionally,
/// Dashboard and Bridge access. The app can scan or paste it to prefill the
/// connection editor without asking the user to type credentials.
class PairingLink {
  static const scheme = 'hermes';
  static const authority = 'pair';

  final String host;
  final int port;
  final String token;
  final String? label;
  final bool useHttps;
  final String? dashboardUrl;
  final String? dashboardUsername;
  final String? dashboardPassword;
  final String? bridgeUrl;
  final String? bridgeToken;

  const PairingLink({
    required this.host,
    required this.port,
    required this.token,
    this.label,
    this.useHttps = false,
    this.dashboardUrl,
    this.dashboardUsername,
    this.dashboardPassword,
    this.bridgeUrl,
    this.bridgeToken,
  });

  /// Builds the canonical `hermes://pair?host=...&port=...&token=...` URI.
  String build() {
    final q = <String, String>{
      'host': host,
      'port': port.toString(),
      'token': token,
      if (label != null && label!.trim().isNotEmpty) 'label': label!.trim(),
      if (useHttps) 'https': '1',
      if (dashboardUrl != null && dashboardUrl!.trim().isNotEmpty)
        'dashboard': dashboardUrl!.trim(),
      if (_canPairDashboardAuth(
        host,
        dashboardUrl,
        dashboardUsername,
        dashboardPassword,
      )) ...{
        'dashboard_user': dashboardUsername!.trim(),
        'dashboard_password': dashboardPassword!,
      },
      if (bridgeUrl != null && bridgeUrl!.trim().isNotEmpty)
        'bridge': bridgeUrl!.trim(),
      if (bridgeToken != null && bridgeToken!.trim().isNotEmpty)
        'bridge_token': bridgeToken!.trim(),
    };
    return Uri(scheme: scheme, host: authority, queryParameters: q).toString();
  }

  /// Parses a pairing URI, returning null when required fields are invalid.
  static PairingLink? tryParse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    Uri uri;
    Map<String, String> q;
    try {
      uri = Uri.parse(text);
      if (uri.scheme.toLowerCase() != scheme) return null;
      if (uri.host.toLowerCase() != authority) return null;
      // queryParameters decodes lazily and can throw on malformed UTF-8.
      q = uri.queryParameters;
    } catch (_) {
      // Parser errors can embed the raw URI, including pairing credentials.
      debugPrint('[pairing] malformed URI (redacted)');
      return null;
    }
    final host = (q['host'] ?? '').trim();
    final token = (q['token'] ?? '').trim();
    if (host.isEmpty || token.isEmpty) return null;
    final port = int.tryParse((q['port'] ?? '').trim());
    if (port == null || port <= 0 || port > 65535) return null;
    final https = (q['https'] ?? '').trim();
    final dash = (q['dashboard'] ?? '').trim();
    final dashUser = q['dashboard_user']?.trim();
    final dashPassword = q['dashboard_password'];
    final hasDashAuth = _canPairDashboardAuth(
      host,
      dash,
      dashUser,
      dashPassword,
    );
    final bridge = (q['bridge'] ?? '').trim();
    final bridgeToken = (q['bridge_token'] ?? '').trim();
    final label = (q['label'] ?? '').trim();
    return PairingLink(
      host: host,
      port: port,
      token: token,
      label: label.isEmpty ? null : label,
      useHttps: https == '1' || https.toLowerCase() == 'true',
      dashboardUrl: dash.isEmpty ? null : dash,
      dashboardUsername: hasDashAuth ? dashUser : null,
      dashboardPassword: hasDashAuth ? dashPassword : null,
      bridgeUrl: bridge.isEmpty ? null : bridge,
      bridgeToken: bridgeToken.isEmpty ? null : bridgeToken,
    );
  }

  // Do not pair Dashboard credentials with a URL to a different host.
  static bool _canPairDashboardAuth(
    String host,
    String? dashboard,
    String? username,
    String? password,
  ) {
    if (dashboard == null ||
        username == null ||
        password == null ||
        username.trim().isEmpty ||
        username.contains(':') ||
        password.isEmpty) {
      return false;
    }
    final uri = Uri.tryParse(dashboard.trim());
    return uri != null &&
        uri.host.toLowerCase() == host.toLowerCase() &&
        uri.userInfo.isEmpty &&
        (uri.scheme == 'http' || uri.scheme == 'https');
  }

  /// Creates a draft for the user to review and save in the editor.
  SavedConnection toDraftConnection() {
    final lbl = (label != null && label!.trim().isNotEmpty)
        ? label!.trim()
        : host;
    return SavedConnection(
      id: 'pair_${DateTime.now().microsecondsSinceEpoch}',
      label: lbl,
      host: host,
      port: port,
      apiKey: token,
      useHttps: useHttps,
      dashboardUrl: (dashboardUrl != null && dashboardUrl!.trim().isNotEmpty)
          ? dashboardUrl!.trim()
          : null,
    );
  }
}
